module main

import os
import time
import pollysql
import vsql

fn main() {
	benchmark() or { panic(err) }
}

fn benchmark() ! {
	root := os.join_path(os.temp_dir(), 'single-index-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := pollysql.create_database(root, pollysql.CreateOptions{})!
	defer { sql.close() }
	sql.query('CREATE TABLE scores (id BIGINT PRIMARY KEY, score BIGINT)')!
	for group_id in 0 .. 4 {
		mut values := []string{}
		for j in 0 .. 128 {
			id := group_id * 128 + j
			values << '(${id},${(id * 37) % 512})'
		}
		sql.query('INSERT INTO scores VALUES ' + values.join(','))!
	}
	sql.query('CREATE INDEX by_score ON scores(score)')!
	for clause, expected in {
		'WHERE score=401':                                                                          [401]
		'WHERE score>400 AND score<405 ORDER BY score ASC':                                         [
			401,
			402,
			403,
			404,
		]
		'WHERE score>=20 AND score<=400 ORDER BY score DESC OFFSET 2 ROWS FETCH FIRST 4 ROWS ONLY': [
			398,
			397,
			396,
			395,
		]
		'ORDER BY score DESC NULLS LAST FETCH FIRST 1 ROW ONLY':                                    [511]
		'WHERE score>511':                                                                          []int{}
	} {
		mut stmt := sql.prepare('SELECT score FROM scores ' + clause)!
		mut samples := []i64{}
		for run in 0 .. 34 {
			timer := time.new_stopwatch()
			mut rows := stmt.query(map[string]vsql.Value{})!
			mut values := []int{}
			for row in rows { values << row.get_int('SCORE')! }
			if run >= 3 { samples << timer.elapsed().microseconds() }
			assert values == expected
		}
		samples.sort()
		println('${clause} p50=${samples[15]}us p95=${samples[29]}us')
	}
}
