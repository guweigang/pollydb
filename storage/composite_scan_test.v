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
