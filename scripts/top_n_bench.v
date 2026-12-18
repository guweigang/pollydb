module main

import pollysql
import os
import time

fn main() {
	benchmark() or { panic(err) }
}

fn benchmark() ! {
	root := os.join_path(os.temp_dir(), 'topn-bench-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := pollysql.create_database(root, pollysql.CreateOptions{})!
	defer { sql.close() }
	sql.query('CREATE TABLE scores (id BIGINT PRIMARY KEY, score BIGINT)')!
	mut values := []string{}
	mut reference := []int{len: 128}
	for id in 0 .. 128 {
		score := (id * 37) % 128
		reference[score] = id
		values << '(${id},${score})'
	}
	sql.query('INSERT INTO scores VALUES ' + values.join(','))!
	for clause, expected in {
		'score FETCH FIRST 8 ROWS ONLY':                     reference[..8]
		'score DESC OFFSET 16 ROWS FETCH FIRST 8 ROWS ONLY': reference[104..112].reverse()
		'score':                                             reference
		'id DESC FETCH FIRST 8 ROWS ONLY':                   [127, 126, 125, 124, 123, 122, 121,
			120]
	} {
		stmt := 'SELECT id FROM scores ORDER BY ' + clause
		mut samples := []i64{}
		for i in 0 .. 24 {
			timer := time.new_stopwatch()
			mut rows := sql.query(stmt)!
			mut ids := []int{}
			for row in rows {
				ids << row.get_int('ID')!
			}
			if i >= 3 { samples << timer.elapsed().microseconds() }
			assert ids == expected
		}
		samples.sort()
		println('${clause} p50=${samples[10]}us p95=${samples[19]}us')
	}
}
