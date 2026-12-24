module storage

import crypto.sha256
import os

const catalog_history_root = 'sql_merge_catalog_history'

fn catalog_history_directory(root string, cid string) string {
	return os.join_path(repository_layout_dir(root), 'catalog_history', cid)
}

// Called under the publication lock. Multiple catalog versions on the same
// commit (possible with direct DDL) are retained and treated as ambiguous.
fn remember_catalog_version(root string, cid string, data []u8) ! {
	if cid == '' || data.len == 0 { return }
	dir := catalog_history_directory(root, cid)
	path := os.join_path(dir, sha256.hexhash(data.bytestr()))
	if !os.exists(path) {
		os.mkdir_all(dir)!
		atomic_write_bytes(path, data)!
	}
}

fn unique_catalog_version(current []u8, next []u8) ![]u8 {
	if next.len == 0 { return current }
	if current.len != 0 && current != next {
		return error_with_code('Ambiguous historical schema', 55000)
	}
	return next
}

// Recover an exact catalog from an existing journal, including journals made
// by older servers that did not archive schema transitions separately.
fn historical_journal_catalog(root string, cid string) ![]u8 {
	path := repository_checkpoint_journal_path(root)
	if !os.exists(path) { return []u8{} }
	mut file := os.open(path)!
	defer { file.close() }
	size := os.file_size(path)
	mut cursor := u64(0)
	mut header_bytes := []u8{len: 24}
	mut catalog := []u8{}
	mut result := []u8{}
	for cursor < size {
		n := file.read_bytes_into(cursor, mut header_bytes)!
		header := decode_checkpoint_journal_header(header_bytes[..n])!
		start := cursor + u64(header.size) + header.nodes + header.commits
		cursor = start + header.catalog
		if cursor > size { return error('incomplete catalog journal') }
		previous := catalog
		if header.catalog > 0 { catalog = read_checkpoint_bytes(file, start, header.catalog)! }
		for _ in 0 .. header.head_count {
			_, name_end := read_checkpoint_head_field(file, cursor, size)!
			old, old_end := read_checkpoint_head_field(file, name_end, size)!
			next, end := read_checkpoint_head_field(file, old_end, size)!
			if old == cid { result = unique_catalog_version(result, previous)! }
			if next == cid { result = unique_catalog_version(result, catalog)! }
			cursor = end
		}
	}
	return result
}

fn (repo PersistentRepository) catalog_at_publication(cid string) ![]u8 {
	root := repository_root_dir_from_metadata_path(repo.path)
	mut guard := acquire_repository_io(root)!
	defer { release_repository_io(mut guard) }
	dir := catalog_history_directory(root, cid)
	mut archived := []u8{}
	if os.is_dir(dir) {
		for name in os.ls(dir)! {
			path := os.join_path(dir, name)
			if name.len != 64 || !os.is_file(path) { continue }
			data := os.read_bytes(path)!
			if sha256.hexhash(data.bytestr()) != name { return error('invalid historical catalog') }
			archived = unique_catalog_version(archived, data)!
		}
	}
	return unique_catalog_version(archived, historical_journal_catalog(root, cid)!)
}

fn build_merge_catalog_history(base Commit, base_catalog []u8, ours Commit, existing []u8, theirs Commit, incoming []u8, cfg ChunkConfig) !Tree {
	mut items := [
		KVPair{ key: ('base:' + base.cid).bytes(), value: base_catalog },
		KVPair{ key: ('target:' + ours.cid).bytes(), value: existing },
		KVPair{ key: ('source:' + theirs.cid).bytes(), value: incoming },
	]
	return Tree.build(items, cfg)!
}

// Find the catalog applicable on the historical side of the newest merge
// that remapped slots. The snapshot is part of the commit's virtual roots
// and travels with its ancestry during regular branch replication.
fn enable_merged_catalog_history(root string) ! {
	path := os.join_path(repository_layout_dir(root), 'merged_catalog_history')
	if !os.exists(path) { atomic_write_bytes(path, [u8(1)])! }
}

fn (mut repo PersistentRepository) merged_history_catalog(cid string, exact_only bool) ![]u8 {
	root := repository_root_dir_from_metadata_path(repo.path)
	if !os.exists(os.join_path(repository_layout_dir(root), 'merged_catalog_history')) {
		return []u8{}
	}
	mut commit := repo.checkout(repo.repo.default_branch)!
	mut fallback := []u8{}
	for commit.cid != '' && commit.cid != cid {
		if ref := commit.virtual_roots.filter(it.name == catalog_history_root)[0] {
			requested := repo.commit_store.get(cid)!
			if commit_is_ancestor(mut repo, cid, commit)! {
				tree := Tree.load(ref.root_cid, mut repo.node_store)!
				items := tree.items()!
				mut candidate := []u8{}
				for prefix in ['base:', 'source:', 'target:'] {
					for item in items {
						key := item.key.bytestr()
						if !key.starts_with(prefix) { continue }
						ancestor := key[prefix.len..]
						if cid == ancestor { return item.value }
						if exact_only { continue }
						head := repo.commit_store.get(ancestor)!
						if commit_is_ancestor(mut repo, requested.cid, head)! {
							candidate = item.value
							break
						}
					}
					if candidate.len > 0 { break }
				}
				if candidate.len > 0 { fallback = candidate.clone() }
				if !exact_only {
					exact := repo.catalog_at_publication(cid)!
					if exact.len > 0 { return exact }
				}
			}
		}
		parent := commit.parent_cids[0] or { break }
		commit = repo.commit_store.get(parent)!
	}
	return fallback
}
