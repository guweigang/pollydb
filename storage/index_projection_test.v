module storage

import os

fn test_narrow_index_reads_anchor_without_a_base_tree() ! {
	dir := os.join_path(os.vtmp_dir(), 'narrow-anchor-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	table := TableDef.new('events', [
		ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('rank', .i64_, true)!,
		ColumnDef.new('visible', .bool_, false)!,
		ColumnDef.new('body', .string_, false)!,
	], ['id'])!
	index := SchemaIndexDef.covering_projected('ranks', 'rank', ['id', 'visible'])!
	assert !index.can_cover_columns([])
	assert index.can_cover_columns(['id', 'rank', 'visible'])
	assert !index.can_cover_columns(['body'])
	db.register_table(TypedTableSpec.new(table, [index])!)!
	session := db.open_session('main')!
	mut seed := TypedWriteSet.new()
	for i in 0 .. 6 {
		mut row := TypedRowData.new()
		row.set('id', i.str())
		if i == 0 { row.set_null('rank') } else { row.set('rank', i64(124)) }
		row.set('visible', i % 2 == 1)
		row.set('body', 'large'.repeat(2048))
		seed.put('events', i.str().bytes(), row)
	}
	session.apply_write_set(mut db, seed, ChunkConfig.default(), CommitMeta{ message: 'seed' })!
	source := session.index_reader(mut db, 'events', 'ranks')!
	mut reader := BranchIndexReader{ ...source, row_root_cid: 'unavailable' }
	columns := ['id', 'rank', 'visible']
	eq := reader.find_rows_covering_projected(i64(124), 0, columns)!
	assert eq.len == 5
	assert eq[0].data.get('rank')! == ColumnValue(i64(124))
	assert !eq[0].data.has('body')
	ordered := reader.find_rows_covering_ordered_projected(NullValue{}, false, [], 0, columns, false)!
	assert ordered.len == 6
	assert ordered[0].data.get('rank')! is NullValue
	assert ordered[1..] == eq
	mut scan := reader.batch_cursor(IndexBatchRequest{ op: 'eq', value: i64(124), columns: columns })!
	assert scan.next_batch(3)! == eq[..3]
	assert scan.next_batch(3)! == eq[3..]
	req := QueryRequest{ table_name: 'events', filters: [
		QueryFilter.eq('rank', i64(124)),
		QueryFilter.eq('visible', true),
	], select_columns: ['id'], limit: 2 }
	first := session.query_page(mut db, req)!
	assert query_plan_uses_projection_pushdown(first.plan)
	assert first.rows.map(it.primary_key.bytestr()) == ['1', '3']
	assert first.cursor.has_more
	assert !first.rows[0].data.has('visible') && !first.rows[0].data.has('rank')
	tx := session.begin_working_set(mut db)!
	assert tx.query_page(req)!.rows == first.rows
	second_req := QueryRequest{ ...req, continuation_token: first.cursor.next_continuation_token }
	second := session.query_page(mut db, second_req)!
	assert second.rows.map(it.primary_key.bytestr()) == ['5']
	assert !second.cursor.has_more
	assert tx.query_page(second_req)!.rows == second.rows
}
