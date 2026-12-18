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
	table_scan := '--table' in os.args
	composite := '--composite' in os.args
	key_only := composite || '--key-only' in os.args
	index := if composite {
		storage.SchemaIndexDef{ name: 'pair', column: 'flag', key_columns: ['flag', 'score'] }
	} else if key_only {
		storage.SchemaIndexDef.new('by_score', 'score')!
	} else {
		storage.SchemaIndexDef.covering_projected('by_score', 'score', ['id'])!
	}
	indexes := if table_scan { []storage.SchemaIndexDef{} } else { [index] }
	db.register_table(storage.TypedTableSpec.new(table, indexes)!)!
	native := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for id in 1 .. 513 {
		mut row := storage.TypedRowData.new()
		row.set('id', i64(id))
		row.set('score', i64(id + 10))
		row.set('flag', i64(id % 2))
		row.set('body', 'x'.repeat(2048))
		key := if table_scan { 'native|${id:03}' } else { 'native|${id}' }
		writes.put('scores', key.bytes(), row)
	}
	native.apply_write_set(mut db, writes, storage.ChunkConfig.default(), storage.CommitMeta{ message: 'scores' })!
	db.close()!
	mut sql := pollysql.open(root, 'main', 'main')!
	defer { sql.close() }
	if '--transaction' in os.args { sql.query('BEGIN')! }
	selected := if key_only { 'score' } else { 'id' }
	control := if key_only { 'id' } else { '*' }
	predicate := if composite { 'flag=1 AND score >= 11' } else { 'score >= 11' }
	residual := if composite { 'id<256' } else { 'flag=1' }
	count := if composite { 256 } else { 512 }
	mut queries := {
		'SELECT ${selected} FROM scores WHERE ${predicate}':                                             count
		'SELECT ${selected} FROM scores WHERE ${predicate} ORDER BY score DESC FETCH FIRST 8 ROWS ONLY': 8
		'SELECT ${selected} FROM scores WHERE ${predicate} AND ${residual}':                             count / 2
		'SELECT ${control} FROM scores WHERE ${predicate}':                                              count
	}
	if table_scan { queries['SELECT id FROM scores'] = count }
	for query, expected in queries {
		column := if query.starts_with('SELECT score') { 'SCORE' } else { 'ID' }
		offset := if column == 'SCORE' { 10 } else { 0 }
		mut stmt := sql.prepare(query)!
		mut samples := []i64{}
		for run in 0 .. 34 {
			timer := time.new_stopwatch()
			mut rows := stmt.query(map[string]vsql.Value{})!
			mut n := 0
			for row in rows {
				id := row.get_int(column)! - offset
				n++
				assert id == if expected == 8 {
					if composite { 513 - 2 * n } else { 513 - n }
				} else if composite || expected == count / 2 {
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
	if '--transaction' in os.args { sql.query('ROLLBACK')! }
}
