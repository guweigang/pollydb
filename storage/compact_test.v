module storage

import os
import time

fn test_compact_repository_lossless_reclaims_orphans_and_preserves_full_history_and_tags() {
	dir := os.join_path(os.temp_dir(), 'pollytree_compact_lossless_${os.getpid()}_${time.utc().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	cfg := ChunkConfig.default()

	mut db := PersistentDatabase.init(dir, 'main') or { panic(err) }
	table := TableDef.new('items', [
		ColumnDef.new('id', .string_, false) or { panic(err) },
		ColumnDef.new('payload', .string_, false) or { panic(err) },
	], ['id']) or { panic(err) }
	spec := TypedTableSpec.new(table, []) or { panic(err) }
	db.register_table(spec) or { panic(err) }

	// Seed commit 1 on main
	mut w1 := TypedWriteSet.new()
	mut r1 := TypedRowData.new()
	r1.set('id', 'k1')
	r1.set('payload', 'v1-initial')
	w1.put('items', 'k1'.bytes(), r1)
	res1 := db.apply_typed_write_set('main', w1, cfg, CommitMeta{
		author:    'tester'
		message:   'c1'
		timestamp: 100
	}) or { panic(err) }
	c1_cid := res1.update.branch.commit_cid

	// Anchor c1 with a tag to verify tag reachability is preserved verbatim.
	db.change_tag('v1.0', c1_cid) or { panic(err) }

	// Commit 2 on main
	mut w2 := TypedWriteSet.new()
	mut r2 := TypedRowData.new()
	r2.set('id', 'k2')
	r2.set('payload', 'v2-second')
	w2.put('items', 'k2'.bytes(), r2)
	res2 := db.apply_typed_write_set('main', w2, cfg, CommitMeta{
		author:    'tester'
		message:   'c2'
		timestamp: 200
	}) or { panic(err) }
	c2_cid := res2.update.branch.commit_cid

	// Create a temporary branch, write large payload commits on it, then drop the branch.
	db.create_branch('temp-exp', c2_cid) or { panic(err) }
	big_blob := 'X'.repeat(8192)
	for i in 0 .. 4 {
		mut wo := TypedWriteSet.new()
		mut ro := TypedRowData.new()
		ro.set('id', 'orphan-${i}')
		ro.set('payload', '${big_blob}-${i}')
		wo.put('items', 'orphan-${i}'.bytes(), ro)
		db.apply_typed_write_set('temp-exp', wo, cfg, CommitMeta{
			author:    'tester'
			message:   'orphan-${i}'
			timestamp: 300 + i
		}) or { panic(err) }
	}
	db.checkpoint() or { panic(err) }

	// Delete the temporary branch from repo metadata so its commits/nodes become unreachable.
	meta_path := repository_metadata_path(dir)
	mut repo_meta := Repository.open_published(meta_path) or { panic(err) }
	repo_meta.branches.delete('temp-exp')
	repo_meta.persist(meta_path) or { panic(err) }
	db.close() or { panic(err) }

	// Also inject an unreferenced orphan chunk directly into nodes.chunk to verify delta + orphan cleanup.
	mut raw_nodes := ChunkStore.open(repository_nodes_path(dir)) or { panic(err) }
	orphan_bytes := 'D'.repeat(4096).bytes()
	orphan_cid := cid_for_bytes(orphan_bytes)
	raw_nodes.put(orphan_cid.bytes(), orphan_bytes) or { panic(err) }
	raw_nodes.checkpoint() or { panic(err) }
	raw_nodes.close()
	assert os.exists(chunk_store_delta_path(repository_nodes_path(dir)))

	// Run lossless compact_repository.
	res := compact_repository(dir) or { panic(err) }
	assert res.commits_before > res.commits_after
	assert res.nodes_before > res.nodes_after
	assert res.reclaimed_bytes > 0
	assert res.branches_preserved == 1
	assert res.tags_preserved == 1
	// Delta logs must be folded into clean sorted `.idx` baselines.
	assert !os.exists(chunk_store_delta_path(repository_nodes_path(dir)))
	assert !os.exists(chunk_store_delta_path(repository_commits_path(dir)))

	// Verify recovery_status is completely healthy.
	status := PersistentRepository.recovery_status(dir) or { panic(err) }
	assert status.repository_exists
	assert status.node_store.chunk_store.index_snapshot_valid
	assert status.commit_store.chunk_store.index_snapshot_valid

	// Re-open database and verify EVERY commit CID, tag, historical snapshot, and current row is 100% intact.
	mut reopened := PersistentDatabase.open(dir, 'main') or { panic(err) }
	defer {
		reopened.close() or {}
	}
	main_branch := reopened.engine.repository.repo.branch('main') or { panic(err) }
	assert main_branch.commit_cid == c2_cid

	refs := read_repository_references(dir) or { panic(err) }
	assert refs.tags['v1.0'] == c1_cid

	// Full ancestry intact with exact original commit CIDs.
	c2 := reopened.repository_commit(c2_cid) or { panic(err) }
	assert c2.cid == c2_cid
	assert c2.parent_cids == [c1_cid]
	c1 := reopened.repository_commit(c1_cid) or { panic(err) }
	assert c1.cid == c1_cid

	// Current main rows intact.
	tx := reopened.begin_transaction('main') or { panic(err) }
	view := tx.indexed_view('items') or { panic(err) }
	got1 := view.get('k1'.bytes()) or { panic(err) }
	p1 := got1.data.get('payload') or { panic('missing payload') }
	match p1 {
		string { assert p1 == 'v1-initial' }
		else { panic('expected string payload') }
	}
	got2 := view.get('k2'.bytes()) or { panic(err) }
	p2 := got2.data.get('payload') or { panic('missing payload') }
	match p2 {
		string { assert p2 == 'v2-second' }
		else { panic('expected string payload') }
	}

	// Historical snapshot at c1 (anchored by tag v1.0) is still readable.
	c1_tree := reopened.repository_commit_tree(c1) or { panic(err) }
	c1_items := c1_tree.items() or { panic(err) }
	assert c1_items.len > 0

	// Subsequent writes after compact continue to work cleanly.
	mut w3 := TypedWriteSet.new()
	mut r3 := TypedRowData.new()
	r3.set('id', 'k3')
	r3.set('payload', 'v3-post-compact')
	w3.put('items', 'k3'.bytes(), r3)
	res3 := reopened.apply_typed_write_set('main', w3, cfg, CommitMeta{
		author:    'tester'
		message:   'c3'
		timestamp: 400
	}) or { panic(err) }
	assert res3.update.branch.commit_cid != ''
	reopened.checkpoint() or { panic(err) }
	tx2 := reopened.begin_transaction('main') or { panic(err) }
	view2 := tx2.indexed_view('items') or { panic(err) }
	got3 := view2.get('k3'.bytes()) or { panic(err) }
	p3 := got3.data.get('payload') or { panic('missing payload') }
	match p3 {
		string { assert p3 == 'v3-post-compact' }
		else { panic('expected string payload') }
	}
}
