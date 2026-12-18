module main

import os
import time
import pollysql
import vsql

fn main() {
	benchmark() or { panic(err) }
}

fn benchmark() ! {
	root := os.join_path(os.temp_dir(), 'sql-cost-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := pollysql.create_database(root, pollysql.CreateOptions{})!
	defer { sql.close() }
	sql.query('CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, score BIGINT, code BIGINT)')!
	for block_id in 0 .. 4 {
		mut values := []string{}
		for offset_id in 0 .. 128 {
			id := block_id * 128 + offset_id
			area := if id == 511 { 2 } else { 1 }
			code := if id == 509 { 1 } else { 2 }
			values << '(${id},${area},${id},${code})'
		}
		sql.query('INSERT INTO parts VALUES ' + values.join(','))!
	}
	sql.query_script('
		CREATE INDEX pair_idx ON parts(area,score);
		CREATE INDEX by_score ON parts(score);
		CREATE INDEX by_code ON parts(code);
	')!
	for predicate, expected in {
		'area=1 AND code=1':     [509]
		'area=2 AND code=2':     [511]
		'code=2 AND score>=510': [510, 511]
		'area=1 AND code=0':     []int{}
		'score=511':             [511]
	} {
		mut stmt := sql.prepare('SELECT id FROM parts WHERE ' + predicate)!
		mut samples := []i64{}
		for run in 0 .. 34 {
			timer := time.new_stopwatch()
			mut rows := stmt.query(map[string]vsql.Value{})!
			mut ids := []int{}
			for row in rows { ids << row.get_int('ID')! }
			if run >= 3 { samples << timer.elapsed().microseconds() }
			ids.sort()
			assert ids == expected
		}
		samples.sort()
		println('${predicate} p50=${samples[15]}us p95=${samples[29]}us')
	}
}
