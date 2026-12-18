module main

import os
import query
import storage
import time

fn main() {
	dir := os.join_path(os.vtmp_dir(), 'polly-cover-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut native := storage.PersistentDatabase.init(dir, 'main')!
	table := storage.TableDef.new('messages', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('topic', .string_, false)!,
		storage.ColumnDef.new('status', .string_, false)!,
		storage.ColumnDef.new('body', .string_, false)!,
	], ['id'])!
	index := storage.SchemaIndexDef.covering_projected('by_topic', 'topic', ['id', 'status'])!
	native.register_table(storage.TypedTableSpec.new(table, [index])!)!
	session := native.open_session('main')!
	mut seed := storage.TypedWriteSet.new()
	body := 'x'.repeat(4096)
	for i in 0 .. 2000 {
		key := '${i:06}'
		mut row := storage.TypedRowData.new()
		row.set('id', key)
		row.set('topic', 'news')
		row.set('status', if i % 4 == 0 { 'live' } else { 'draft' })
		row.set('body', body)
		seed.put('messages', key.bytes(), row)
	}
	session.apply_write_set(mut native, seed, storage.ChunkConfig.default(), storage.CommitMeta{ message: 'seed' })!
	native.close()!
	mut db := query.open_database(dir, 'main')!
	defer { db.close() or {} }
	s := db.begin_session('main')!
	for filtered in [false, true] {
		mut filters := [query.Filter.eq('topic', query.QueryValue.string_value('news'))]
		if filtered { filters << query.Filter.eq('status', query.QueryValue.string_value('live')) }
		req := query.Request{ table_name: 'messages', filters: filters, select_columns: ['id'], limit: 100 }
		mut times := []i64{}
		for i in 0 .. 22 {
			sw := time.new_stopwatch()
			page := query.query_page(s, mut db, req)!
			elapsed := sw.elapsed().microseconds()
			assert page.rows.len == 100 && page.cursor.has_more
			for j, row in page.rows {
				idx := if filtered { 4 * j } else { j }
				assert row.primary_key.bytestr() == '${idx:06}'
				assert row.data.has('id') && !row.data.has('status') && !row.data.has('topic') && !row.data.has('body')
			}
			if i > 0 { times << elapsed }
		}
		times.sort()
		println('filtered=${filtered} p50_us=${times[10]} p95_us=${times[19]}')
	}
}
