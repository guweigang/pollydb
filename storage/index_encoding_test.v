module storage

import os

fn test_index_frame_roundtrips_arbitrary_bytes_and_preserves_order() ! {
	values := [u8(0), 1, 124, 255]
	mut keys := [][]u8{}
	keys << []u8{}
	for b in values {
		keys << [b]
		for c in values { keys << [b, c] }
	}
	mut before := []u8{}
	for key in keys {
		for pk in keys {
			encoded := build_index_entry_key([], key, pk)
			assert compare_key_bytes(before, encoded) < 0
			value, row := split_index_suffix(encoded)!
			assert value == key && row == pk
			before = encoded.clone()
		}
	}
	for bad in [[u8(0)], [u8(0), 1], [u8(0), 255], [u8(124), 1]] {
		_, _ := split_index_suffix(bad) or { continue }
		assert false
	}
}

fn index_encoding_table() !TableDef {
	return TableDef.new('codes', [ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('name', .string_, false)!, ColumnDef.new('raw', .bytes_, false)!], ['id'])
}

fn index_encoding_row(id string, name string) TypedRowData {
	mut row := TypedRowData.new()
	row.set('id', id)
	row.set('name', name)
	row.set('raw', name.bytes())
	return row
}

fn test_v2_collisions_ranges_anchors_and_split_writes() ! {
	dir := os.join_path(os.vtmp_dir(), 'index-v2-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	table := index_encoding_table()!
	db.register_table(TypedTableSpec.new(table, [SchemaIndexDef.new('names', 'name')!,
		SchemaIndexDef.covering('bytes', 'raw')!])!)!
	session := db.open_session('main')!
	keys := ['empty', 'b|c', 'b|c\x00', 'nul', 'ab', 'c', 'high']
	names := ['', 'a', 'a', 'a\x00', 'ab', 'a|b', 'z']
	mut seed := TypedWriteSet.new()
	for i, key in keys { seed.put('codes', key.bytes(), index_encoding_row(key, names[i])) }
	session.apply_write_set(mut db, seed, ChunkConfig.default(), CommitMeta{})!
	tx := session.begin_working_set(mut db)!
	assert session.lookup_index(mut db, 'codes', 'names', 'a|b', 0)!.map(it.primary_key.bytestr()) == ['c']
	assert tx.lookup_index('codes', 'names', 'a', 0)!.map(it.primary_key.bytestr()) == keys[1..3]
	assert session.lookup_index_between(mut db, 'codes', 'names', 'a', 'ab', 0)!.map(it.primary_key.bytestr()) == keys[1..5]
	assert session.lookup_index_ordered(mut db, 'codes', 'names', 'a', true, 'b|c'.bytes(), 1, false)![0].primary_key == keys[2].bytes()
	assert tx.lookup_index_prefix_reverse('codes', 'names', 'a', 0)!.map(it.primary_key.bytestr()) == keys[1..6].reverse()
	mut reader := session.index_reader(mut db, 'codes', 'bytes')!
	assert reader.find_rows_covering_prefix('a\x00'.bytes(), 0)!.map(it.primary_key.bytestr()) == ['nul']
	mut scan := reader.batch_cursor(IndexBatchRequest{ op: 'ordered' })!
	for key in keys {
		assert scan.next_batch(1)![0].primary_key == key.bytes()
	}
	assert scan.next_batch(1)!.len == 0
	mut changes := TypedWriteSet.new()
	changes.delete('codes', 'b|c'.bytes())
	changes.put('codes', 'c'.bytes(), index_encoding_row('c', 'a|b|c'))
	session.apply_write_set(mut db, changes, ChunkConfig{ enable_split_backed_working_set: true }, CommitMeta{})!
	assert session.lookup_index(mut db, 'codes', 'names', 'a|b', 0)!.len == 0
	assert session.lookup_index(mut db, 'codes', 'names', 'a|b|c', 0)![0].primary_key == 'c'.bytes()
	assert session.lookup_index(mut db, 'codes', 'names', 'a', 0)!.map(it.primary_key.bytestr()) == [keys[2]]
}

fn test_v1_collision_rebuild_is_private_and_history_is_byte_identical() ! {
	dir := os.join_path(os.vtmp_dir(), 'index-v1-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	table := index_encoding_table()!
	codec := TypedRowCodec.new(table)
	db.register_table(TypedTableSpec.new(table, [SchemaIndexDef.covering('names', 'name')!])!)!
	left := codec.encode(index_encoding_row('b|c', 'a'))!
	right := codec.encode(index_encoding_row('c', 'a|b'))!
	// One v1 index record survived the physical collision.
	legacy := Tree.build([
		KVPair{ key: 't|codes|b|c'.bytes(), value: left },
		KVPair{ key: 't|codes|c'.bytes(), value: right },
		KVPair{ key: 'i|codes|names|\x01a|b|c'.bytes(), value: right },
	], ChunkConfig.default())!
	old := db.engine.commit_to_branch('main', legacy, CommitMeta{ timestamp: 11 })!.snapshot.commit
	db.close()!
	db = PersistentDatabase.open(dir, 'main')!
	session := db.open_session('main')!
	before := db.engine.repository.node_store.pending.len
	mut reader := db.snapshot_index_reader_for_commit(old.cid, 'codes', 'names')!
	assert reader.find_rows_covering('a', 0)![0].primary_key == 'b|c'.bytes()
	assert reader.find_rows_prefix('a', 0)!.len == 2
	assert session.lookup_index(mut db, 'codes', 'names', 'a|b', 0)![0].primary_key == 'c'.bytes()
	tx := session.begin_working_set(mut db)!
	assert tx.lookup_index('codes', 'names', 'a', 0)![0].primary_key == 'b|c'.bytes()
	assert db.engine.checkout('main')! == old
	assert db.engine.repository.node_store.pending.len == before
	mut changes := TypedWriteSet.new()
	changes.put('codes', 'c'.bytes(), index_encoding_row('c', 'new'))
	next := session.apply_write_set(mut db, changes, ChunkConfig.default(), CommitMeta{ timestamp: 12 })!.update.snapshot
	assert next.commit.parent_cids == [old.cid]
	assert next.tree.prefix_scan('i|'.bytes(), 0)!.len == 0
	assert next.tree.prefix_scan('i2|'.bytes(), 0)!.len == 2
	db.checkpoint()!
	db.close()!
	db = PersistentDatabase.open(dir, 'main')!
	defer { db.close() or {} }
	assert db.engine.commit_by_cid(old.cid)! == old
	assert Tree.load(old.root_cid, mut db.engine.repository.node_store)!.items()! == legacy.items()!
	pinned := db.begin_session(SessionOptions.for_commit('main', old.cid))!
	assert pinned.lookup_index(mut db, 'codes', 'names', 'a|b', 0)![0].primary_key == 'c'.bytes()
	assert db.open_session('main')!.lookup_index(mut db, 'codes', 'names', 'new', 0)![0].primary_key == 'c'.bytes()
}

fn test_v1_split_roots_are_read_from_rows_and_preserved_after_split_commit() ! {
	dir := os.join_path(os.vtmp_dir(), 'legacy-split-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	table := index_encoding_table()!
	codec := TypedRowCodec.new(table)
	spec := TypedTableSpec.new(table, [SchemaIndexDef.new('names', 'name')!])!
	db.register_table(spec)!
	cfg := ChunkConfig.default()
	rows := Tree.build([
		KVPair{ key: 't|codes|b|c'.bytes(), value: codec.encode(index_encoding_row('b|c', 'a'))! },
		KVPair{ key: 't|codes|c'.bytes(), value: codec.encode(index_encoding_row('c', 'a|b'))! },
	], cfg)!
	old_index := Tree.build([KVPair{ key: 'i|codes|names|\x01a|b|c'.bytes() }], cfg)!
	split := TypedSplitTransaction{
		tables: {
			'codes': SplitTableView.new('codes', rows, {
				'names': old_index
			})
		}
		specs:  {
			'codes': spec
		}
	}
	split.persist_split_roots(mut db.engine.repository.node_store)!
	manifest := split.rows_tree(cfg)!
	old := db.engine.commit_to_branch_with_virtual_roots('main', manifest, CommitMeta{ timestamp: 1 },
		split.split_virtual_roots(manifest.root.cid))!.snapshot.commit
	db.close()!
	db = PersistentDatabase.open(dir, 'main')!
	defer { db.close() or {} }
	session := db.open_session('main')!
	assert session.lookup_index(mut db, 'codes', 'names', 'a', 0)![0].primary_key == 'b|c'.bytes()
	mut writes := TypedWriteSet.new()
	writes.delete('codes', 'c'.bytes())
	session.apply_write_set(mut db, writes, ChunkConfig{ enable_split_backed_working_set: true }, CommitMeta{ timestamp: 2 })!
	assert session.lookup_index(mut db, 'codes', 'names', 'a|b', 0)!.len == 0
	assert session.lookup_index(mut db, 'codes', 'names', 'a', 0)![0].primary_key == 'b|c'.bytes()
	mut pinned := db.snapshot_index_reader_for_commit(old.cid, 'codes', 'names')!
	assert pinned.find_rows_prefix('a', 0)!.len == 2
	assert db.engine.commit_by_cid(old.cid)! == old
	assert Tree.load(old_index.root.cid, mut db.engine.repository.node_store)!.items()! == old_index.items()!
}

fn test_untyped_index_v1_rebuild_uses_raw_fields() ! {
	codec := RowCodec.new(['tag'])!
	mut row := RowData.new()
	row.set('tag', [u8(0), 124, 255])
	old := Tree.build([
		KVPair{ key: 't|docs|key|tail'.bytes(), value: codec.encode(row)! },
		KVPair{ key: 'i|docs|tags|\x00|\xff|key|tail'.bytes() },
	], ChunkConfig.default())!
	view := IndexedSchemaView.new(SchemaView.new(TableView.new(old, 'docs'), codec),
		[SchemaIndexDef.new('tags', 'tag')!])!
	assert view.find_by_index('tags', [u8(0), 124, 255], 0)![0].primary_key == 'key|tail'.bytes()
	assert old.prefix_scan('i|'.bytes(), 0)!.len == 1
}
