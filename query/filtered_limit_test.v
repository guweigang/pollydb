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
	stats := first.timings.index_scan
	assert stats.measured && stats.stopped_at_limit
	assert stats.batches == 4 && stats.candidate_rows == 320
	assert stats.base_rows == 320 && stats.anchor_skips == 0
	assert stats.evaluated_rows == 221 && stats.matched_rows == 3
	assert (stats.selectivity() or { -1.0 }) == f64(3) / 221
	assert first.timings.returned_rows == 2
	assert query_page_profiled_in_transaction(tx, req)!.timings.index_scan == stats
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
	empty := query_page_profiled(s, mut db, Request{
		...req
		filters: [Filter.eq('bucket', QueryValue.string_value('absent'))]
	})!
	assert empty.timings.index_scan.measured
	assert empty.timings.index_scan.candidate_rows == 0
	assert !empty.timings.index_scan.stopped_at_limit
	assert empty.timings.index_scan.selectivity() == none
	rejected := query_page_profiled(s, mut db, Request{
		...req
		filters: [req.filters[0], Filter.eq('flag', QueryValue.string_value('missing'))]
	})!
	assert rejected.timings.index_scan.evaluated_rows == 900
	assert rejected.timings.index_scan.matched_rows == 0
	assert (rejected.timings.index_scan.selectivity() or { -1.0 }) == 0.0
	assert !rejected.timings.index_scan.stopped_at_limit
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
	direct := query_page_profiled(s, mut db, reverse)!.timings.index_scan
	assert direct.measured && direct.batches == 1
	assert direct.candidate_rows == 3 && direct.base_rows == 3
	assert direct.evaluated_rows == 3 && direct.stopped_at_limit
	ordered := Request{ ...reverse, filters: []Filter{} }
	ordered_head := query_page_profiled(s, mut db, ordered)!
	assert ordered_head.page.rows == head.rows
	assert ordered_head.timings.index_scan == direct
	for direction in [OrderDirection.asc, OrderDirection.desc] {
		inclusive := Request{
			...ordered
			order_by: Order{ column_name: 'bucket', direction: direction }
			has_start_index_value: true
			start_index_value: QueryValue.string_value('b')
		}
		anchored := query_page_profiled(s, mut db, inclusive)!
		assert anchored.timings.index_scan.candidate_rows == 3
		assert anchored.page.rows[0].primary_key.bytestr() == (if direction == .asc { '0000' } else { '0899' })
		assert anchored.page.rows == query_page_in_transaction(tx, inclusive)!.rows
	}
	ordered_next := Request{ ...ordered, continuation_token: ordered_head.page.cursor.next_continuation_token }
	ordered_tail := query_page_profiled_in_transaction(tx, ordered_next)!
	assert ordered_tail.page.rows.map(it.primary_key.bytestr()) == ['0897', '0896']
	assert ordered_tail.timings.index_scan.candidate_rows == 3
	assert ordered_tail.page.rows == query_page(s, mut db, ordered_next)!.rows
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

fn test_execution_profile_counts_covering_and_base_reads() ! {
	dir := os.join_path(os.vtmp_dir(), 'profile-covering-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut native := storage.PersistentDatabase.init(dir, 'main')!
	table := storage.TableDef.new('events', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('bucket', .string_, false)!,
		storage.ColumnDef.new('flag', .string_, false)!,
		storage.ColumnDef.new('body', .string_, false)!,
	], ['id'])!
	index := storage.SchemaIndexDef.covering_projected('by_bucket', 'bucket', ['id', 'flag'])!
	native.register_table(storage.TypedTableSpec.new(table, [index])!)!
	session := native.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for i in 0 .. 20 {
		key := '${i:02}'
		mut row := storage.TypedRowData.new()
		row.set('id', key)
		row.set('bucket', 'b')
		row.set('flag', if i % 4 == 0 { 'yes' } else { 'no' })
		row.set('body', 'body')
		writes.put('events', key.bytes(), row)
	}
	session.apply_write_set(mut native, writes, storage.ChunkConfig.default(), storage.CommitMeta{ message: 'seed' })!
	native.close()!
	mut db := open_database(dir, 'main')!
	defer { db.close() or {} }
	s := db.begin_session('main')!
	tx := s.begin_working_set(mut db)!
	for column in ['id', 'body'] {
		req := Request{ table_name: 'events', filters: [
			Filter.eq('bucket', QueryValue.string_value('b')),
			Filter.eq('flag', QueryValue.string_value('yes')),
		], select_columns: [column], limit: 2 }
		page := query_page_profiled(s, mut db, req)!
		stats := page.timings.index_scan
		assert stats.measured && stats.batches == 1
		assert stats.candidate_rows == 20
		assert stats.evaluated_rows == 9 && stats.matched_rows == 3
		assert stats.base_rows == (if column == 'id' { 0 } else { 20 })
		assert query_page_profiled_in_transaction(tx, req)!.timings.index_scan == stats
		assert page.page.rows.map(it.primary_key.bytestr()) == ['00', '04']
		assert page.page.cursor.has_more
		anchored := query_page_profiled(s, mut db, Request{ ...req, start_primary_key: '11'.bytes() })!
		assert anchored.timings.index_scan.anchor_skips == 12
		assert anchored.timings.index_scan.evaluated_rows == 8
		assert anchored.timings.index_scan.matched_rows == 2
		assert !anchored.timings.index_scan.stopped_at_limit
		assert !anchored.page.cursor.has_more
	}
}

fn test_key_only_pages_with_duplicate_integer_keys() ! {
	dir := os.join_path(os.vtmp_dir(), 'key-only-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := init_database(dir, 'main')!
	defer { db.close() or {} }
	table := storage.TableDef.new('scores', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('rank', .i64_, false)!,
	], ['id'])!
	db.db.register_table(storage.TypedTableSpec.new(table, [storage.SchemaIndexDef.new('by_rank', 'rank')!])!)!
	session := db.begin_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for i in 0 .. 6 {
		mut row := storage.TypedRowData.new()
		row.set('id', i.str())
		row.set('rank', i64(124 + i / 3))
		writes.put('scores', i.str().bytes(), row)
	}
	session.session.apply_write_set(mut db.db, writes, storage.ChunkConfig.default(), storage.CommitMeta{})!
	tx := session.begin_working_set(mut db)!
	req := Request{ table_name: 'scores', filters: [Filter.eq('rank', QueryValue.i64_value(124))], select_columns: ['rank'], limit: 2 }
	first := query_page_profiled(session, mut db, req)!
	assert plan_uses_projection_pushdown(first.page.plan)
	assert first.page.rows.map(it.primary_key.bytestr()) == ['0','1']
	assert first.timings.index_scan.candidate_rows == 3 && first.timings.index_scan.base_rows == 0
	assert query_page_profiled_in_transaction(tx, req)!.timings.index_scan == first.timings.index_scan
	next := Request{ ...req, continuation_token: first.page.cursor.next_continuation_token }
	last := query_page_profiled_in_transaction(tx, next)!
	assert last.page.rows.map(it.primary_key.bytestr()) == ['2']
	assert !last.page.cursor.has_more && last.timings.index_scan.base_rows == 0
	all := Request{ ...req, limit: 0 }
	full := query_page_profiled(session, mut db, all)!
	assert full.timings.index_scan.candidate_rows == 3 && full.timings.index_scan.base_rows == 0
	assert query_page_profiled_in_transaction(tx, all)!.timings.index_scan == full.timings.index_scan
	control := query_page_profiled(session, mut db, Request{ ...req, select_columns: ['id'] })!
	assert control.timings.index_scan.base_rows == 3
}

fn test_binary_index_continuations_preserve_empty_values_and_non_utf8_primary_keys() ! {
	dir := os.join_path(os.vtmp_dir(), 'binary-page-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut native := storage.PersistentDatabase.init(dir, 'main')!
	table := storage.TableDef.new('events', [
		storage.ColumnDef.new('id', .bytes_, false)!,
		storage.ColumnDef.new('raw', .bytes_, false)!,
		storage.ColumnDef.new('label', .string_, false)!,
	], ['id'])!
	native.register_table(storage.TypedTableSpec.new(table, [
		storage.SchemaIndexDef.new('raws', 'raw')!,
		storage.SchemaIndexDef.covering('labels', 'label')!,
	])!)!
	session := native.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	mut keys := [][]u8{}
	for i, label in ['', 'a', 'a', 'a\x00', 'a\x00|', 'ab', 'a|', 'a|z'] {
		pk := [u8(255), 0, 124, u8(i)]
		keys << pk
		mut row := storage.TypedRowData.new()
		row.set('id', pk)
		row.set('raw', label.bytes())
		row.set('label', label)
		writes.put('events', pk, row)
	}
	session.apply_write_set(mut native, writes, storage.ChunkConfig.default(), storage.CommitMeta{})!
	native.close()!
	mut db := open_database(dir, 'main')!
	defer { db.close() or {} }
	s := db.begin_session('main')!
	tx := s.begin_working_set(mut db)!
	for filter in [Filter.prefix('raw', QueryValue.bytes_value([])), Filter.prefix('label', QueryValue.string_value(''))] {
		for direction in [OrderDirection.asc, .desc] {
			mut token := ''
			for i in 0 .. keys.len {
				req := Request{ table_name: 'events', filters: [filter], limit: 1,
					order_by: Order{ column_name: filter.column_name, direction: direction }, continuation_token: token }
				page := query_page(s, mut db, req)!
				assert page.rows.len == 1
				assert page.rows[0].primary_key == keys[if direction == .asc { i } else { keys.len - 1 - i }]
				assert query_page_in_transaction(tx, req)!.rows == page.rows
				assert page.cursor.has_more == (i + 1 < keys.len)
				token = page.cursor.next_continuation_token
			}
		}
	}
}
