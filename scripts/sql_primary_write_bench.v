module main

import os
import time
import pollysql
import storage
import vsql

fn main() {
	benchmark() or { panic(err) }
}

fn benchmark() ! {
	root := os.join_path(os.temp_dir(), 'sql-primary-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('items', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('body', .string_, false)!,
	], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [])!)!
	session := db.open_session('main')!
	mut seed := storage.TypedWriteSet.new()
	for id in 0 .. 1024 {
		mut row := storage.TypedRowData.new()
		row.set('id', i64(id))
		row.set('body', 'x'.repeat(512))
		seed.put('items', id.str().bytes(), row)
	}
	session.apply_write_set(mut db, seed, storage.ChunkConfig.default(), storage.CommitMeta{})!
	db.close()!
	mut sql := pollysql.open(root, 'main', 'main')!
	defer { sql.close() }
	sql.query('BEGIN')!
	for name, query in {
		'insert':        "INSERT INTO items VALUES (:id, 'new') RETURNING id"
		'conflict':      "INSERT INTO items VALUES (:id, 'new') ON CONFLICT (id) DO NOTHING RETURNING id"
		'upsert-insert': "INSERT INTO items VALUES (:id, 'new') ON CONFLICT (id) DO NOTHING RETURNING id"
		'update':        "UPDATE items SET body='changed' WHERE id=:id RETURNING id"
		'upsert-update': "INSERT INTO items VALUES (:id, 'replaced') ON CONFLICT (id) DO UPDATE SET body=excluded.body RETURNING id"
		'delete':        "DELETE FROM items WHERE id=:id RETURNING id"
	} {
		mut stmt := sql.prepare(query)!
		mut samples := []i64{}
		for i in 0 .. 34 {
			id := match name {
				'insert' { 1024 + i }
				'upsert-insert' { 2048 + i }
				else { i }
			}
			timer := time.new_stopwatch()
			mut rows := stmt.query({
				'id': vsql.new_bigint_value(id)
			})!
			if name != 'conflict' {
				assert (rows.next() or { panic('missing returned row') }).get_int('ID')! == id
			}
			assert rows.next() == none
			elapsed := timer.elapsed().microseconds()
			if i == 0 && name == 'insert' { println('first p50=${elapsed}us') }
			if i >= 3 { samples << elapsed }
		}
		samples.sort()
		println('${name} p50=${samples[15]}us p95=${samples[29]}us')
	}
	sql.query('ROLLBACK')!
}
