module storage

import os
import time

pub struct CompactResult {
pub:
	root_dir            string
	commits_before      int
	commits_after       int
	nodes_before        int
	nodes_after         int
	commit_bytes_before u64
	commit_bytes_after  u64
	node_bytes_before   u64
	node_bytes_after    u64
	index_bytes_before  u64
	index_bytes_after   u64
	reclaimed_bytes     i64
	branches_preserved  int
	tags_preserved      int
	duration_ms         i64
}

fn compact_file_size_or_zero(path string) u64 {
	if !os.exists(path) {
		return 0
	}
	return os.file_size(path)
}

fn compact_cleanup_temp_store(base_path string) {
	invalidate_chunk_index_cache(base_path)
	os.rm(base_path) or {}
	os.rm(chunk_store_index_path(base_path)) or {}
	os.rm(chunk_store_delta_path(base_path)) or {}
}

// compact_repository performs lossless garbage collection and index compaction
// (equivalent to `git gc`). Every commit reachable from any branch or tag
// (along with its full parent ancestry, data tree, and virtual roots) is
// preserved verbatim without modifying any commit CID. Only unreachable,
// orphaned, or duplicate chunks are removed, and fresh sorted `.idx` baselines
// are written with any `.idx.delta` log folded away.
pub fn compact_repository(root_dir string) !CompactResult {
	mut sw := time.new_stopwatch()
	meta_path := repository_metadata_path(root_dir)
	nodes_path := repository_nodes_path(root_dir)
	commits_path := repository_commits_path(root_dir)
	if !os.exists(meta_path) && !os.exists(nodes_path) && !os.exists(commits_path) {
		return error('repository not found at ${root_dir}')
	}

	mut guard := acquire_repository_io(root_dir)!
	defer {
		release_repository_io(mut guard)
	}

	// Ensure all committed journal entries are folded into chunk files first.
	replay_checkpoint_journal(root_dir)!

	commits_idx_path := chunk_store_index_path(commits_path)
	commits_delta_path := chunk_store_delta_path(commits_path)
	nodes_idx_path := chunk_store_index_path(nodes_path)
	nodes_delta_path := chunk_store_delta_path(nodes_path)

	commit_bytes_before := compact_file_size_or_zero(commits_path)
	node_bytes_before := compact_file_size_or_zero(nodes_path)
	index_bytes_before := compact_file_size_or_zero(commits_idx_path) +
		compact_file_size_or_zero(commits_delta_path) +
		compact_file_size_or_zero(nodes_idx_path) +
		compact_file_size_or_zero(nodes_delta_path)

	repo := load_repository_heads(meta_path, 'main')!
	refs := read_repository_references(root_dir)!

	mut commit_queue := []string{}
	mut branches_preserved := 0
	for _, head in repo.branches {
		branches_preserved++
		if head != '' {
			commit_queue << head
		}
	}
	mut tags_preserved := 0
	for _, target in refs.tags {
		tags_preserved++
		if target != '' {
			commit_queue << target
		}
	}

	mut old_commits := ChunkStore.open(commits_path)!
	mut old_commits_closed := false
	defer {
		if !old_commits_closed {
			old_commits.close_without_checkpoint()
		}
	}
	mut old_nodes := ChunkStore.open(nodes_path)!
	mut old_nodes_closed := false
	defer {
		if !old_nodes_closed {
			old_nodes.close_without_checkpoint()
		}
	}

	commits_before := old_commits.checkpoint_info().index_entries
	nodes_before := old_nodes.checkpoint_info().index_entries

	// Verify all branch heads and tags resolve before rewriting anything.
	for cid in commit_queue {
		if !old_commits.has(cid.bytes()) {
			return error('missing referenced commit ${cid}; aborting compact')
		}
	}

	suffix := '${os.getpid()}.${time.utc().unix_nano()}.compact.tmp'
	commits_tmp_path := '${commits_path}.${suffix}'
	nodes_tmp_path := '${nodes_path}.${suffix}'
	mut committed := false
	defer {
		if !committed {
			compact_cleanup_temp_store(commits_tmp_path)
			compact_cleanup_temp_store(nodes_tmp_path)
		}
	}

	mut new_commits := ChunkStore.open(commits_tmp_path)!
	mut new_commits_closed := false
	defer {
		if !new_commits_closed {
			new_commits.close_without_checkpoint()
		}
	}
	mut new_nodes := ChunkStore.open(nodes_tmp_path)!
	mut new_nodes_closed := false
	defer {
		if !new_nodes_closed {
			new_nodes.close_without_checkpoint()
		}
	}

	// 1. Stream all reachable commits (full parent DAG, lossless).
	mut seen_commits := map[string]bool{}
	mut node_queue := []string{}
	mut commit_batch := []ChunkPayload{cap: 128}
	for commit_queue.len > 0 {
		cid := commit_queue.pop()
		if cid == '' || cid in seen_commits {
			continue
		}
		raw := old_commits.get(cid.bytes()) or {
			return error('missing ancestor commit ${cid}; aborting compact')
		}
		commit := Commit.from_data(raw)!
		if commit.cid != cid {
			return error('corrupt commit ${cid} (computed ${commit.cid}); aborting compact')
		}
		seen_commits[cid] = true
		commit_batch << ChunkPayload{
			cid:  cid.bytes()
			data: raw
		}
		if commit_batch.len >= 128 {
			_ = new_commits.put_many_streaming(commit_batch)!
			commit_batch.clear()
		}
		for parent in commit.parent_cids {
			if parent != '' && parent !in seen_commits {
				commit_queue << parent
			}
		}
		if commit.root_cid != '' {
			node_queue << commit.root_cid
		}
		for virtual in commit.virtual_roots {
			if virtual.root_cid != '' && (virtual.fresh || old_nodes.has(virtual.root_cid.bytes())) {
				node_queue << virtual.root_cid
			}
		}
	}
	if commit_batch.len > 0 {
		_ = new_commits.put_many_streaming(commit_batch)!
		commit_batch.clear()
	}

	// 2. Stream all reachable Prolly-tree & virtual-root nodes.
	mut seen_nodes := map[string]bool{}
	mut node_batch := []ChunkPayload{cap: 256}
	for node_queue.len > 0 {
		cid := node_queue.pop()
		if cid == '' || cid in seen_nodes {
			continue
		}
		data := old_nodes.get(cid.bytes()) or {
			return error('missing reachable node ${cid}; aborting compact')
		}
		if cid_for_bytes(data) != cid {
			return error('corrupt node ${cid}; aborting compact')
		}
		seen_nodes[cid] = true
		layout := NodeLayout.from_bytes(data)!
		if layout.kind == .internal {
			for i in 0 .. layout.item_count {
				child_cid := layout.child_cid_view(i)!.bytestr()
				if child_cid != '' && child_cid !in seen_nodes {
					node_queue << child_cid
				}
			}
		}
		node_batch << ChunkPayload{
			cid:  cid.bytes()
			data: data
		}
		if node_batch.len >= 256 {
			_ = new_nodes.put_many_streaming(node_batch)!
			node_batch.clear()
		}
	}
	if node_batch.len > 0 {
		_ = new_nodes.put_many_streaming(node_batch)!
		node_batch.clear()
	}

	// 3. Flush and build clean sorted `.idx` baselines for compacted stores.
	new_commits.checkpoint()!
	new_nodes.checkpoint()!
	// Ensure empty stores still produce a valid baseline index snapshot.
	if seen_commits.len == 0 && !os.exists(chunk_store_index_path(commits_tmp_path)) {
		new_commits.persist_index_snapshot(true)!
	}
	if seen_nodes.len == 0 && !os.exists(chunk_store_index_path(nodes_tmp_path)) {
		new_nodes.persist_index_snapshot(true)!
	}
	new_commits.close_without_checkpoint()
	new_commits_closed = true
	new_nodes.close_without_checkpoint()
	new_nodes_closed = true

	// Release old handles before replacing files (required on Windows too).
	old_commits.close_without_checkpoint()
	old_commits_closed = true
	old_nodes.close_without_checkpoint()
	old_nodes_closed = true

	// 4. Atomically swap compacted chunk stores and their clean `.idx` files.
	atomic_replace_file(commits_tmp_path, commits_path)!
	atomic_replace_file(chunk_store_index_path(commits_tmp_path), commits_idx_path)!
	os.rm(commits_delta_path) or {}
	os.rm(chunk_store_delta_path(commits_tmp_path)) or {}

	atomic_replace_file(nodes_tmp_path, nodes_path)!
	atomic_replace_file(chunk_store_index_path(nodes_tmp_path), nodes_idx_path)!
	os.rm(nodes_delta_path) or {}
	os.rm(chunk_store_delta_path(nodes_tmp_path)) or {}
	committed = true

	// Persist current repo metadata atomically so branch_heads.journal is folded
	// and cross-process PublishedCatalogCache observes the new repo.meta inode.
	repo.persist(meta_path)!
	os.rm(repository_branch_head_journal_path(root_dir)) or {}

	// Invalidate cached index snapshots and published catalog views for this repo.
	invalidate_chunk_index_cache(commits_tmp_path)
	invalidate_chunk_index_cache(nodes_tmp_path)
	invalidate_chunk_index_cache(commits_path)
	invalidate_chunk_index_cache(nodes_path)
	invalidate_published_catalog(root_dir)

	commit_bytes_after := compact_file_size_or_zero(commits_path)
	node_bytes_after := compact_file_size_or_zero(nodes_path)
	index_bytes_after := compact_file_size_or_zero(commits_idx_path) +
		compact_file_size_or_zero(commits_delta_path) +
		compact_file_size_or_zero(nodes_idx_path) +
		compact_file_size_or_zero(nodes_delta_path)

	total_before := i64(commit_bytes_before + node_bytes_before + index_bytes_before)
	total_after := i64(commit_bytes_after + node_bytes_after + index_bytes_after)

	return CompactResult{
		root_dir:            root_dir
		commits_before:      commits_before
		commits_after:       seen_commits.len
		nodes_before:        nodes_before
		nodes_after:         seen_nodes.len
		commit_bytes_before: commit_bytes_before
		commit_bytes_after:  commit_bytes_after
		node_bytes_before:   node_bytes_before
		node_bytes_after:    node_bytes_after
		index_bytes_before:  index_bytes_before
		index_bytes_after:   index_bytes_after
		reclaimed_bytes:     total_before - total_after
		branches_preserved:  branches_preserved
		tags_preserved:      tags_preserved
		duration_ms:         sw.elapsed().milliseconds()
	}
}
