module storage

import os

fn test_composite_bounds_skip_neighbors_and_keep_suffixes_across_batches() ! {
	dir := os.join_path(os.vtmp_dir(), 'composite-bounds-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	table := TableDef.new('events', [ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('grp', .i64_, false)!, ColumnDef.new('seq', .i64_, false)!], ['id'])!
	index := SchemaIndexDef{ name: 'pair', column: 'grp', key_columns: ['grp', 'seq', 'id'] }
	db.register_table(TypedTableSpec.new(table, [index])!)!
	session := db.open_session('main')!
	mut writes := TypedWriteSet.new()
	for i in 0 .. 200 {
		key := '|${i:03}'
		mut row := TypedRowData.new()
		row.set('id', key)
		row.set('grp', i64(i / 100))
		row.set('seq', i64((i % 100) / 2 - 25))
		writes.put('events', key.bytes(), row)
	}
	session.apply_write_set(mut db, writes, ChunkConfig.default(), CommitMeta{ timestamp: 1 })!
	reader := session.index_reader(mut db, 'events', 'pair')!
	tx := session.begin_working_set(mut db)!
	bounds := index.composite_range(table, [
		IndexRangePredicate{ column: 'seq', op: '<=', value: i64(0) },
		IndexRangePredicate{ column: 'grp', op: 'eq', value: i64(1) },
		IndexRangePredicate{ column: 'seq', op: '>', value: i64(-2) },
	])!
	assert bounds.equalities == 1 && bounds.ranged
	req := IndexBatchRequest{ op: 'composite', composite: bounds }
	mut scan := reader.batch_cursor(req)!
	assert scan.next_batch(1)!.map(it.primary_key.bytestr()) == ['|148']
	assert scan.profile(1, 0, 1, 1).candidate_rows == 1
	assert scan.next_batch(64)!.map(it.primary_key.bytestr()) == ['|149', '|150', '|151']
	assert scan.next_batch(1)!.len == 0
	mut rev := tx.index_batch_cursor('events', 'pair', IndexBatchRequest{ ...req, reverse: true })!
	assert rev.next_batch(64)!.map(it.primary_key.bytestr()) == ['|151', '|150', '|149', '|148']
}

fn test_composite_projection_combines_tuple_and_payload_without_primary_tree() ! {
	dir := os.join_path(os.vtmp_dir(), 'tuple-projection-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	table := TableDef.new('items', [
		ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('grp', .i64_, false)!,
		ColumnDef.new('label', .string_, true)!,
		ColumnDef.new('raw', .bytes_, false)!,
		ColumnDef.new('extra', .bool_, false)!,
	], ['id'])!
	index := SchemaIndexDef{ name: 'triple', column: 'grp', key_columns: ['grp','label','raw'], stores_row: true, stored_columns: ['extra'] }
	db.register_table(TypedTableSpec.new(table, [index])!)!
	session := db.open_session('main')!
	mut seed := TypedWriteSet.new()
	mut originals := map[string]TypedRowData{}
	for i, label in ['', '', 'a|b', '中', 'a|b'] {
		key := 'row|${i}'
		mut row := TypedRowData.new()
		row.set('id', key)
		row.set('grp', i64(-124))
		if i == 0 { row.set_null('label') } else { row.set('label', label) }
		row.set('raw', [u8(0), 124, 255])
		row.set('extra', i % 2 == 0)
		originals[key] = row
		seed.put('items', key.bytes(), row)
	}
	session.apply_write_set(mut db, seed, ChunkConfig.default(), CommitMeta{})!
	source := session.index_reader(mut db, 'items', index.name)!
	reader := BranchIndexReader{ ...source, row_root_cid: 'unavailable' }
	tx := session.begin_working_set(mut db)!
	bounds := index.composite_range(table, [IndexRangePredicate{ column: 'grp', op: 'eq', value: i64(-124) }])!
	for columns in [['label','raw'], ['grp','raw','extra'], ['extra','label','raw','grp']] {
		assert index.covers_projection(table, columns)
		req := IndexBatchRequest{ op: 'composite', composite: bounds, columns: columns, reverse: true }
		mut scan := reader.batch_cursor(req)!
		mut staged := tx.index_batch_cursor('items', index.name, req)!
		mut seen := []string{}
		for {
			rows := scan.next_batch(2)!
			assert rows == staged.next_batch(2)!
			if rows.len == 0 { break }
			for row in rows {
				key := row.primary_key.bytestr()
				assert key in originals && key !in seen
				seen << key
				for name in table.column_names() {
					assert row.data.has(name) == (name in columns)
					if name in columns { assert row.data.get(name)! == originals[key].get(name)! }
				}
			}
		}
		assert seen.len == 5
		assert scan.profile(0,0,0,0).base_rows == 0
		assert staged.profile(0,0,0,0).base_rows == 0
	}
	assert !index.covers_projection(table, ['label','id'])
	mut fallback := source.batch_cursor(IndexBatchRequest{ op: 'composite', composite: bounds, columns: ['label','id'] })!
	assert fallback.next_batch(8)!.len == 5
	assert fallback.profile(0,0,0,0).base_rows == 5
}

fn test_composite_projection_rejects_truncated_or_invalid_fields() ! {
	table := TableDef.new('items', [ColumnDef.new('id', .string_, false)!, ColumnDef.new('tag', .string_, true)!], ['id'])!
	index := SchemaIndexDef{ name: 'pair', column: 'id', key_columns: ['id','tag'] }
	projection := index.composite_projection(table, ['id','tag'])
	codec := TypedRowCodec.new(table)
	valid := [u8(1), `0`, `1`, 0, `0`, `0`, 0]
	assert projection.decode(codec, valid, [])!.get('tag')! is NullValue
	for key in [valid[..6], valid[..4], [u8(1), `0`, `1`, `f`, 0, `0`, `0`, 0],
		[u8(1), `0`, `1`, `x`, `x`, 0, `0`, `0`, 0], [u8(1), `0`, `1`, 0, `0`, `0`, 0, 0]] {
		projection.decode(codec, key, []) or { continue }
		assert false, 'accepted invalid composite key'
	}
}
