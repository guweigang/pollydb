module storage

import os

fn batch_fixture() !(Tree, []KVPair, ChunkConfig) {
	cfg := ChunkConfig{ min_size: 128, max_size: 256 }
	mut items := []KVPair{}
	for i in 0 .. 400 {
		items << KVPair{ key: 'key-${i:04}'.bytes(), value: 'payload-${i}'.bytes() }
	}
	return Tree.build_sorted(items, cfg)!, items, cfg
}

fn test_persistent_delta_fallback_history_and_reopen() ! {
	base, items, cfg := batch_fixture()!
	next := base.put(KVPair{ key: items[177].key, value: 'changed'.bytes() }, cfg)!
	dir := os.join_path(os.vtmp_dir(), 'delta-store-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'nodes')
	mut store := PersistentNodeStore.open(path)!
	store.put_tree(base)!
	count := store.pending.len
	diff := store.put_delta(base, next)!
	assert diff.added_cids.len > 0 && diff.added_cids.len < next.nodes.len
	assert store.pending.len == count + diff.added_cids.len
	assert store.complete_root == next.root.cid
	before := store.pending_journal_records().len
	assert store.put_delta(next, next)!.added_cids.len == 0
	assert store.pending_journal_records().len == before
	store.checkpoint()!
	store.close()
	mut reopened := PersistentNodeStore.open(path)!
	defer { reopened.close() }
	assert Tree.load(base.root.cid, mut reopened)!.items()! == items
	assert Tree.load(next.root.cid, mut reopened)!.items()! == next.items()!
	mut other := PersistentNodeStore.open(os.join_path(dir, 'other'))!
	defer { other.close() }
	other.put(base.nodes.get(base.root.cid) or { panic('missing root') })!
	other.put_delta(base, next)!
	assert Tree.load(next.root.cid, mut other)!.items()! == next.items()!
}

struct BatchCountingStore {
mut:
	store MemoryNodeStore
	reads map[string]int
}

fn (mut s BatchCountingStore) get_bytes(cid []u8) ![]u8 {
	s.reads[cid.bytestr()]++
	return s.store.get_bytes(cid)
}

fn test_multi_get_groups_paths_and_preserves_order_and_duplicates() ! {
	tree, items, _ := batch_fixture()!
	mut store := BatchCountingStore{ store: MemoryNodeStore.new() }
	store.store.put_tree(tree)!
	assert Tree.multi_get_in_byte_store(tree.root.cid, [], mut store)!.len == 0
	assert store.reads.len == 0
	expected := [items[399], items[17], items[0], items[17], items[18], items[173]]
	result := Tree.multi_get_in_byte_store(tree.root.cid, expected.map(it.key), mut store)!
	assert result == expected
	assert store.reads.len < tree.nodes.len
	for _, count in store.reads {
		assert count == 1
	}
	Tree.multi_get_in_byte_store(tree.root.cid, [items[0].key, 'missing'.bytes()], mut store) or {
		assert err.msg().contains('key not found')
		return
	}
	assert false
}

fn test_snapshot_batches_survive_disabled_write_diff_and_compat_limit() ! {
	dir := os.join_path(os.vtmp_dir(), 'snapshot-batches-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	table := TableDef.new('events', [
		ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('group_id', .i64_, false)!,
		ColumnDef.new('flag', .string_, false)!,
	], ['id'])!
	db.register_table(TypedTableSpec.new(table, [SchemaIndexDef.new('groups', 'group_id')!])!)!
	session := db.open_session('main')!
	mut seed := TypedWriteSet.new()
	for i in 0 .. 160 {
		mut row := TypedRowData.new()
		row.set('id', '${i:03}')
		row.set('group_id', i64(124))
		row.set('flag', 'old')
		seed.put('events', '${i:03}'.bytes(), row)
	}
	initial := session.apply_write_set(mut db, seed, ChunkConfig.default(), CommitMeta{ message: 'initial' })!
	pinned := db.begin_session(SessionOptions.for_commit('main', initial.update.branch.commit_cid))!
	mut changes := TypedWriteSet.new()
	mut changed := TypedRowData.new()
	changed.set('id', '000')
	changed.set('group_id', i64(125))
	changed.set('flag', 'new')
	changes.put('events', '000'.bytes(), changed)
	result := session.apply_write_set(mut db, changes, ChunkConfig{ enable_write_diff: false }, CommitMeta{ message: 'change' })!
	assert result.transaction_update.diff.added_cids.len == 0
	assert db.engine.repository.node_store.complete_root == result.update.snapshot.tree.root.cid
	db.checkpoint()!
	rows := pinned.get_rows_projected(mut db, 'events', ['000'.bytes(), '001'.bytes()], ['flag'])!
	assert rows[0].data.get('flag')! == ColumnValue('old')
	assert !rows[0].data.has('id')
	request := QueryRequest{
		table_name: 'events'
		filters:    [QueryFilter.eq('group_id', i64(124)), QueryFilter.eq('flag', 'old')]
		limit:      1
	}
	page := pinned.query_page_profiled(mut db, request)!
	assert page.page.rows[0].primary_key.bytestr() == '000'
	assert page.page.cursor.has_more
	assert page.timings.fetched_rows == 2
	stats := page.timings.index_scan
	assert stats.measured && stats.batches == 1
	assert stats.candidate_rows == 64 && stats.base_rows == 64
	assert stats.evaluated_rows == 2 && stats.matched_rows == 2
	assert stats.stopped_at_limit && stats.anchor_skips == 0
	current := session.query_page(mut db, request)!
	assert current.rows[0].primary_key.bytestr() == '001'
	tx := session.begin_working_set(mut db)!
	assert tx.query_page(request)!.rows == current.rows
	assert tx.query_page_profiled(request)!.timings.index_scan == stats
}

fn test_multi_get_sparse_wide_nodes_and_dense_leaf_share_paths() ! {
	// Each 16-byte record makes the fixed cut land every 256 keys.
	cfg := ChunkConfig{ min_size: 4096, max_size: 4096 }
	mut items := []KVPair{}
	for i in 0 .. 16384 {
		items << KVPair{ key: '${i:06}'.bytes(), value: [u8(i >> 8), u8(i)] }
	}
	tree := Tree.build_sorted(items, cfg)!
	root := tree.root_node()!
	assert root.level == 1
	assert root.child_refs()!.len == 64
	mut store := BatchCountingStore{ store: MemoryNodeStore.new() }
	store.store.put_tree(tree)!
	expected := [items.last(), items[256], items[255], items[256]]
	rows := Tree.multi_get_in_byte_store(tree.root.cid, expected.map(it.key), mut store)!
	assert rows == expected
	assert store.reads.len == 4
	for _, count in store.reads { assert count == 1 }
	assert rows[1].value.data != rows[3].value.data
	assert rows[1].key.data != rows[3].key.data
	store.reads.clear()
	mut mixed := items[32..96].clone()
	mixed << items.last()
	assert Tree.multi_get_in_byte_store(tree.root.cid, mixed.map(it.key), mut store)! == mixed
	assert store.reads.len == 3
	for _, count in store.reads { assert count == 1 }
	Tree.multi_get_in_byte_store(tree.root.cid, [items[256].key, '000255a'.bytes()], mut store) or {
		assert err.msg().contains('key not found')
		return
	}
	assert false
}
