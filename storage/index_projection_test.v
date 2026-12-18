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

fn test_plain_fixed_width_keys_require_no_base_tree() ! {
	dir := os.join_path(os.vtmp_dir(), 'plain-fixed-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	table := TableDef.new('samples', [
		ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('rank', .i64_, true)!,
		ColumnDef.new('visible', .bool_, false)!,
		ColumnDef.new('weight', .f32_, false)!,
		ColumnDef.new('price', .f64_, false)!,
	], ['id'])!
	mut indexes := []SchemaIndexDef{}
	for name in ['rank','visible','weight','price'] {
		index := SchemaIndexDef.new('by_' + name, name)!
		assert index.covers_projection(table, [name])
		assert !index.covers_projection(table, [name,'id'])
		assert !index.covers_projection(table, [])
		indexes << index
	}
	text := SchemaIndexDef.new('by_id', 'id')!
	assert !text.covers_projection(table, ['id'])
	composite := SchemaIndexDef{name: 'pair', column: 'rank', key_columns: ['rank','visible']}
	assert composite.covers_projection(table, ['rank'])
	assert !composite.covers_projection(table, ['rank', 'id'])
	db.register_table(TypedTableSpec.new(table, indexes)!)!
	session := db.open_session('main')!
	mut seed := TypedWriteSet.new()
	mut originals := map[string]TypedRowData{}
	for i in 0 .. 5 {
		mut row := TypedRowData.new()
		id := 'key|${i}'
		row.set('id', id)
		if i == 0 { row.set_null('rank') } else { row.set('rank', if i == 1 { i64(-9) } else { i64(124) }) }
		row.set('visible', i % 2 == 1)
		row.set('weight', f64(i) - 2.5)
		row.set('price', f64(i) * -0.125)
		seed.put('samples', id.bytes(), row)
		originals[id] = row
	}
	session.apply_write_set(mut db, seed, ChunkConfig.default(), CommitMeta{})!
	tx := session.begin_working_set(mut db)!
	for index in indexes {
		source := session.index_reader(mut db, 'samples', index.name)!
		reader := BranchIndexReader{ ...source, row_root_cid: 'unavailable' }
		req := IndexBatchRequest{ op: 'ordered', reverse: true, columns: [index.column] }
		mut scan := reader.batch_cursor(req)!
		mut staged := tx.index_batch_cursor('samples', index.name, req)!
		mut keys := []string{}
		for {
			rows := scan.next_batch(2)!
			assert staged.next_batch(2)! == rows
			if rows.len == 0 { break }
			for row in rows {
				key := row.primary_key.bytestr()
				assert key !in keys && key in originals
				keys << key
				assert row.data.get(index.column)! == originals[key].get(index.column)!
				assert !row.data.has('id')
			}
		}
		assert keys.len == 5
		assert scan.profile(0,0,0,0).base_rows == 0
		assert staged.profile(0,0,0,0).base_rows == 0
	}
	req := QueryRequest{ table_name: 'samples', filters: [QueryFilter.eq('rank', i64(124))], select_columns: ['rank'], limit: 2 }
	first := session.query_page_profiled(mut db, req)!
	assert first.page.rows.len == 2 && first.page.cursor.has_more
	assert first.timings.index_scan.measured && first.timings.index_scan.base_rows == 0
	assert tx.query_page_profiled(req)!.timings.index_scan == first.timings.index_scan
}
