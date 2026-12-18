module query

import os
import storage

fn test_filtered_limit_batches_resume_and_transaction() ! {
	dir := os.join_path(os.vtmp_dir(), 'filtered-page-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut native := storage.PersistentDatabase.init(dir, 'main')!
	table := storage.TableDef.new('events', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('bucket', .string_, false)!,
		storage.ColumnDef.new('flag', .string_, false)!,
	], ['id'])!
	native.register_table(storage.TypedTableSpec.new(table, [storage.SchemaIndexDef.new('by_bucket', 'bucket')!])!)!
	session := native.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for i in 0 .. 900 {
		key := if i == 64 { '0063a' } else { '${i:04}' }
		mut row := storage.TypedRowData.new()
		row.set('id', key)
		row.set('bucket', 'b')
		row.set('flag', if i in [63, 64, 220, 300, 310] { 'yes' } else { 'no' })
		writes.put('events', key.bytes(), row)
	}
	session.apply_write_set(mut native, writes, storage.ChunkConfig.default(), storage.CommitMeta{ message: 'seed' })!
	projected := session.get_rows_projected(mut native, 'events', ['0063a'.bytes(), '0063'.bytes(),
		'0063a'.bytes()], ['flag'])!
	assert projected.map(it.primary_key.bytestr()) == ['0063a', '0063', '0063a']
	assert projected[0].data.has('flag') && !projected[0].data.has('id')
	native.close()!
	mut db := open_database(dir, 'main')!
	defer { db.close() or {} }
	s := db.begin_session('main')!
	tx := s.begin_working_set(mut db)!
	req := Request{ table_name: 'events', filters: [
		Filter.eq('bucket', QueryValue.string_value('b')),
		Filter.eq('flag', QueryValue.string_value('yes')),
	], select_columns: ['id'], limit: 2 }
	first := query_page_profiled(s, mut db, req)!
	assert first.page.rows.map(it.primary_key.bytestr()) == ['0063', '0063a']
	assert first.timings.fetched_rows == 3
	assert first.timings.fetch_scan_items > 200 && first.timings.fetch_scan_items < 900
	assert first.page.cursor.has_more
	assert !first.page.rows[0].data.has('flag')
	second_req := Request{ ...req, continuation_token: first.page.cursor.next_continuation_token }
	second := query_page(s, mut db, second_req)!
	assert second.rows.map(it.primary_key.bytestr()) == ['0220', '0300']
	assert second.cursor.has_more
	last := query_page(s, mut db, Request{ ...req, continuation_token: second.cursor.next_continuation_token })!
	assert last.rows.map(it.primary_key.bytestr()) == ['0310']
	assert !last.cursor.has_more
	assert query_page_in_transaction(tx, second_req)!.rows == second.rows
	for filter in [Filter.prefix('bucket', QueryValue.string_value('b')),
		Filter.after('bucket', QueryValue.string_value('a')),
		Filter.before('bucket', QueryValue.string_value('c')),
		Filter.between('bucket', QueryValue.string_value('a'), QueryValue.string_value('c'))] {
		page_req := Request{ ...req, filters: [filter, req.filters[1]] }
		assert query_page(s, mut db, page_req)!.rows == first.page.rows
		assert query_page_in_transaction(tx, page_req)!.rows == first.page.rows
	}
	reverse := Request{ table_name: 'events', filters: [Filter.prefix('bucket', QueryValue.string_value('b'))], order_by: Order{ column_name: 'bucket', direction: .desc }, limit: 2 }
	head := query_page(s, mut db, reverse)!
	assert head.rows.map(it.primary_key.bytestr()) == ['0899', '0898']
	tail := Request{ ...reverse, continuation_token: head.cursor.next_continuation_token }
	assert query_page(s, mut db, tail)!.rows.map(it.primary_key.bytestr()) == ['0897', '0896']
	assert query_page_in_transaction(tx, tail)!.rows.map(it.primary_key.bytestr()) == [
		'0897',
		'0896',
	]
}

fn test_filtered_plan_chooses_index_covering_predicates_and_selection() ! {
	table := storage.TableDef.new('documents', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('category', .string_, false)!,
		storage.ColumnDef.new('status', .string_, false)!,
		storage.ColumnDef.new('body', .string_, false)!,
	], ['id'])!
	spec := storage.TypedTableSpec.new(table, [
		storage.SchemaIndexDef.covering_projected('id_only', 'category', ['id'])!,
		storage.SchemaIndexDef.covering_projected('with_status', 'category', ['id', 'status'])!,
	])!
	compiled := query_spec(spec, map[string]ProjectionDef{})
	request := Request{
		table_name:     'documents'
		select_columns: ['id']
		filters:        [
			Filter.eq('category', QueryValue.string_value('news')),
			Filter.eq('status', QueryValue.string_value('published')),
		]
		limit:          3
	}
	plan := preview_plan_from_spec(compiled, request)!
	assert plan.index_name == 'with_status'
	assert plan_uses_projection_pushdown(plan)
	assert query_projected_fetch_columns_query(plan, request.select_columns) == ['id', 'status', 'category']
	fallback := preview_plan_from_spec(compiled, Request{
		...request
		select_columns: ['body']
	})!
	assert !plan_uses_projection_pushdown(fallback)
}
