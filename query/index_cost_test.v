module query

import storage
import os

fn cost_rows(rare_start int) storage.TypedWriteSet {
	mut writes := storage.TypedWriteSet.new()
	for i in 0 .. 200 {
		key := '${i:03}'
		mut row := storage.TypedRowData.new()
		row.set('id', key)
		row.set('region', 'west')
		row.set('tag', if i >= rare_start { 'rare' } else { 'common' })
		writes.put('events', key.bytes(), row)
	}
	return writes
}

fn test_cost_plan_tracks_snapshots_and_pins_continuation_filter() ! {
	dir := os.join_path(os.vtmp_dir(), 'plan-cost-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := init_database(dir, 'main')!
	defer { db.close() or {} }
	table := storage.TableDef.new('events', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('region', .string_, false)!,
		storage.ColumnDef.new('tag', .string_, false)!,
	], ['id'])!
	db.db.register_table(storage.TypedTableSpec.new(table, [
		storage.SchemaIndexDef.covering('by_region', 'region')!,
		storage.SchemaIndexDef.new('by_tag', 'tag')!,
	])!)!
	session := db.begin_session('main')!
	cfg := storage.ChunkConfig.default()
	seed := session.session.apply_write_set(mut db.db, cost_rows(190), cfg, storage.CommitMeta{ timestamp: 1 })!
	pinned := Session{ session: db.db.begin_session(storage.SessionOptions.for_commit('main', seed.update.branch.commit_cid))! }
	region := Filter.eq('region', QueryValue.string_value('west'))
	tag := Filter.eq('tag', QueryValue.string_value('rare'))
	request := Request{ table_name: 'events', filters: [region, tag], limit: 3 }
	assert preview_plan_in_session(session, request)!.index_name == 'by_region'
	plan := preview_plan_with_costs(session, mut db, request)!
	assert plan.index_name == 'by_tag'
	assert plan.index_choice.selected == 1
	assert plan.index_choice.ranges.map(it.entries) == [200, 10]
	assert plan.index_choice.ranges.map(it.base_rows) == [0, 10]
	assert plan.index_choice.ranges.map(it.work) == [i64(200), 20]
	first := query_page_profiled(session, mut db, request)!
	assert first.page.plan == plan
	assert first.timings.index_scan.candidate_rows == 10
	assert first.page.rows.map(it.primary_key.bytestr()) == ['190', '191', '192']
	next := Request{ ...request, continuation_token: first.page.cursor.next_continuation_token }
	assert query_page(session, mut db, next)!.rows.map(it.primary_key.bytestr()) == [
		'193',
		'194',
		'195',
	]
	for predicate in [Filter.prefix('tag', QueryValue.string_value('ra')),
		Filter.between('tag', QueryValue.string_value('r'), QueryValue.string_value('s')),
		Filter.after('tag', QueryValue.string_value('d'))] {
		page := query_page(session, mut db, Request{ ...request, filters: [region, predicate] })!
		assert page.rows == first.page.rows
		assert page.plan.index_choice.ranges[1].entries == 10
	}
	none_found := query_page(session, mut db, Request{
		...request
		filters: [region, Filter.eq('tag', QueryValue.string_value('absent'))]
	})!
	assert none_found.rows.len == 0
	assert none_found.plan.index_name == 'by_tag'
	assert none_found.plan.index_choice.ranges[1].entries == 0
	// The next image has 120 matches. The covering scan costs 200 and
	// probing 120 base rows would cost 240.
	mut tx := session.session.begin_working_set(mut db.db)!
	tx.apply_write_set(cost_rows(80), cfg)!
	local := Transaction{ tx: tx }
	assert preview_plan_in_transaction(local, request)!.index_name == 'by_region'
	assert query_page_in_transaction(local, request)!.plan.index_choice.ranges[1].entries == 120
	assert query_page_in_transaction(local, next)!.rows.map(it.primary_key.bytestr()) == [
		'193',
		'194',
		'195',
	]
	assert preview_plan_with_costs(session, mut db, request)!.index_name == 'by_tag'
	tx.commit(mut db.db, storage.CommitMeta{ timestamp: 2 })!
	assert preview_plan_with_costs(session, mut db, request)!.index_name == 'by_region'
	assert preview_plan_with_costs(pinned, mut db, request)! == plan
	resumed := query_page(session, mut db, next)!
	assert resumed.plan.index_choice.token_pinned && resumed.plan.index_name == 'by_tag'
	assert resumed.rows.map(it.primary_key.bytestr()) == ['193', '194', '195']
	assert query_page(session, mut db, Request{ ...request, filters: [region] })!.plan.index_choice.selected == -1
	query_page(session, mut db, Request{ ...next, filters: [region] }) or {
		assert err.msg().contains('continuation token')
		return
	}
	assert false
}

fn test_prefix_related_string_ranges_keep_every_match_across_pages() ! {
	dir := os.join_path(os.vtmp_dir(), 'plan-bounds-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := init_database(dir, 'main')!
	defer { db.close() or {} }
	table := storage.TableDef.new('docs', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('tag', .string_, false)!,
	], ['id'])!
	db.db.register_table(storage.TypedTableSpec.new(table, [storage.SchemaIndexDef.new('by_tag', 'tag')!])!)!
	session := db.begin_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for key in ['q', 'r', 'ra', 'rare', 's', 't'] {
		mut row := storage.TypedRowData.new()
		row.set('id', key)
		row.set('tag', key)
		writes.put('docs', key.bytes(), row)
	}
	session.session.apply_write_set(mut db.db, writes, storage.ChunkConfig.default(), storage.CommitMeta{ timestamp: 1 })!
	tx := session.begin_working_set(mut db)!
	r := QueryValue.string_value('r')
	rare := QueryValue.string_value('rare')
	for i, filter in [Filter.between('tag', r, rare), Filter.after('tag', r),
		Filter.before('tag', rare)] {
		req := Request{ table_name: 'docs', filters: [filter] }
		expected := [['r', 'ra', 'rare'], ['ra', 'rare', 's', 't'], ['q', 'r', 'ra']][i]
		mut keys := query_page(session, mut db, req)!.rows.map(it.primary_key.bytestr())
		keys.sort()
		assert keys == expected
		mut token := ''
		mut paged := []string{}
		for _ in 0 .. 7 {
			part := Request{ ...req, limit: 1, continuation_token: token }
			page := query_page(session, mut db, part)!
			assert query_page_in_transaction(tx, part)!.rows == page.rows
			paged << page.rows.map(it.primary_key.bytestr())
			if !page.cursor.has_more { break }
			token = page.cursor.next_continuation_token
		}
		paged.sort()
		assert paged == expected
	}
}
