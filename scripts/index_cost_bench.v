module main

import os
import query
import storage
import time

fn main() {
	dir := os.join_path(os.vtmp_dir(), 'index-cost-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut native := storage.PersistentDatabase.init(dir, 'main')!
	table := storage.TableDef.new('events', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('region', .string_, false)!,
		storage.ColumnDef.new('tag', .string_, false)!,
	], ['id'])!
	native.register_table(storage.TypedTableSpec.new(table, [
		storage.SchemaIndexDef.covering('by_region', 'region')!,
		storage.SchemaIndexDef.new('by_tag', 'tag')!,
	])!)!
	mut seed := storage.TypedWriteSet.new()
	for i in 0 .. 10000 {
		key := '${i:05}'
		mut row := storage.TypedRowData.new()
		row.set('id', key)
		row.set('region', 'west')
		row.set('tag', if i >= 9980 { 'rare' } else { 'common' })
		seed.put('events', key.bytes(), row)
	}
	native.open_session('main')!.apply_write_set(mut native, seed, storage.ChunkConfig.default(), storage.CommitMeta{ message: 'seed' })!
	native.close()!
	mut db := query.open_database(dir, 'main')!
	defer { db.close() or {} }
	session := db.begin_session('main')!
	for tag in ['rare', 'common'] {
		req := query.Request{
			table_name: 'events'
			filters:    [
				query.Filter.eq('region', query.QueryValue.string_value('west')),
				query.Filter.eq('tag', query.QueryValue.string_value(tag)),
			]
			limit:      10
		}
		mut us := []i64{}
		mut detail := ''
		mut first := i64(0)
		for i in 0 .. 22 {
			sw := time.new_stopwatch()
			page := query.query_page_profiled(session, mut db, req)!
			elapsed := sw.elapsed().microseconds()
			if i > 0 { us << elapsed } else { first = elapsed }
			assert page.page.rows.len == 10 && page.page.cursor.has_more
			offset := if tag == 'rare' { 9980 } else { 0 }
			for j, row in page.page.rows {
				assert row.primary_key.bytestr() == '${offset + j:05}'
			}
			stats := page.timings.index_scan
			detail = 'index=${page.page.plan.index_name} candidates=${stats.candidate_rows} base=${stats.base_rows}'
		}
		us.sort()
		println('tag=${tag} ${detail} first_us=${first} p50_us=${us[10]} p95_us=${us[19]}')
	}
}
