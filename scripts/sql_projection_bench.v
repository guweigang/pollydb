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
	root := os.join_path(os.temp_dir(), 'sql-projection-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('scores', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('score', .i64_, false)!,
		storage.ColumnDef.new('flag', .i64_, false)!,
		storage.ColumnDef.new('body', .string_, false)!,
	], ['id'])!
	index := storage.SchemaIndexDef.covering_projected('by_score', 'score', ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [index])!)!
	native := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for id in 1 .. 513 {
		mut row := storage.TypedRowData.new()
		row.set('id', i64(id))
		row.set('score', i64(id + 10))
		row.set('flag', i64(id % 2))
		row.set('body', 'x'.repeat(2048))
		writes.put('scores', 'native|${id}'.bytes(), row)
	}
	native.apply_write_set(mut db, writes, storage.ChunkConfig.default(), storage.CommitMeta{ message: 'scores' })!
	db.close()!
	mut sql := pollysql.open(root, 'main', 'main')!
	defer { sql.close() }
	for query, expected in {
		'SELECT id FROM scores WHERE score >= 11':                                             512
		'SELECT id FROM scores WHERE score >= 11 ORDER BY score DESC FETCH FIRST 8 ROWS ONLY': 8
		'SELECT id FROM scores WHERE score >= 11 AND flag=1':                                  256
		'SELECT * FROM scores WHERE score >= 11':                                              512
	} {
		mut stmt := sql.prepare(query)!
		mut samples := []i64{}
		for run in 0 .. 34 {
			timer := time.new_stopwatch()
			mut rows := stmt.query(map[string]vsql.Value{})!
			mut n := 0
			for row in rows {
				id := row.get_int('ID')!
				n++
				assert id == if expected == 8 {
					513 - n
				} else if expected == 256 {
					2 * n - 1
				} else {
					n
				}
				if query.starts_with('SELECT *') {
					assert row.get_string('BODY')!.len == 2048
				}
			}
			if run >= 3 { samples << timer.elapsed().microseconds() }
			assert n == expected
		}
		samples.sort()
		println('${query} p50=${samples[15]}us p95=${samples[29]}us')
	}
}
