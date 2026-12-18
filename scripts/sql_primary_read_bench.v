module main

import os
import pollysql
import storage
import time
import vsql

fn main() {
	benchmark() or { panic(err) }
}

fn benchmark() ! {
	root := os.join_path(os.temp_dir(), 'sql-primary-read-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('items', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('qty', .i64_, false)!,
		storage.ColumnDef.new('body', .string_, false)!,
	], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [])!)!
	session := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for i in 0 .. 512 {
		mut row := storage.TypedRowData.new()
		row.set('id', i64(i))
		row.set('qty', i64(3 * i))
		row.set('body', 'x'.repeat(512))
		writes.put('items', i.str().bytes(), row)
	}
	session.apply_write_set(mut db, writes, storage.ChunkConfig.default(), storage.CommitMeta{})!
	db.close()!
	for mode in ['snapshot', 'transaction'] {
		mut sql := pollysql.open(root, 'main', 'main')!
		if mode == 'transaction' { sql.query('BEGIN')! }
		mut stmt := sql.prepare('SELECT qty FROM items WHERE id=:id')!
		for kind in ['hit', 'miss'] {
			mut samples := []i64{}
			for run in 0 .. 34 {
				id := if kind == 'hit' { (run * 137 + 23) % 512 } else { 512 + run }
				timer := time.new_stopwatch()
				mut rows := stmt.query({
					'id': vsql.new_bigint_value(id)
				})!
				if kind == 'hit' {
					assert (rows.next() or { panic('missing hit') }).get_int('QTY')! == 3 * id
				}
				assert rows.next() == none
				elapsed := timer.elapsed().microseconds()
				if run == 0 && kind == 'hit' { println('${mode} first=${elapsed}us') }
				if run >= 3 { samples << elapsed }
			}
			samples.sort()
			println('${mode} ${kind} p50=${samples[15]}us p95=${samples[29]}us')
		}
		if mode == 'transaction' { sql.query('ROLLBACK')! }
		sql.close()
	}
}
