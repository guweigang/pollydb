module main

import pollysql
import os
import time

fn main() { run_bench() or { panic(err) } }

fn run_bench() ! {
	root := os.join_path(os.temp_dir(), 'composite-bench-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := pollysql.create_database(root, pollysql.CreateOptions{})!
	defer { sql.close() }
	sql.query('CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, number BIGINT)')!
	for batch in 0 .. 16 {
		mut values := []string{}
		for i in 0 .. 256 {
			id := batch * 256 + i
			values << '(${id},${id / 2048},${id / 256})'
		}
		sql.query('INSERT INTO parts VALUES ' + values.join(','))!
	}
	sql.query('CREATE INDEX pair_idx ON parts(area,number)')!
	for predicate, expected in {
		'area=1':                              8
		'area=1 AND number>=15 AND number<16': 8
		'area=1 AND number=15':                8
		'area=1 AND number>15':                0
	} {
		stmt := 'SELECT id FROM parts WHERE ' + predicate + ' FETCH FIRST 8 ROWS ONLY'
		mut samples := []i64{}
		for i in 0 .. 34 {
			timer := time.new_stopwatch()
			mut rows := sql.query(stmt)!
			mut count := 0
			for row in rows {
				id := row.get_int('ID')!
				assert id >= if predicate == 'area=1' { 2048 } else { 3840 }
				count++
			}
			assert count == expected
			if i >= 3 { samples << timer.elapsed().microseconds() }
		}
		samples.sort()
		println('${predicate} p50=${samples[15]}us p95=${samples[29]}us')
	}
}
