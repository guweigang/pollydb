module main

import pollysql
import os
import time

fn main() {
	benchmark() or { panic(err) }
}

fn benchmark() ! {
	root := os.join_path(os.temp_dir(), 'ordered-bench-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := pollysql.create_database(root, pollysql.CreateOptions{})!
	defer { sql.close() }
	sql.query('CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, number BIGINT)')!
	mut values := []string{}
	for id in 0 .. 256 {
		values << '(${id},${id / 128},${id % 128})'
	}
	sql.query('INSERT INTO parts VALUES ' + values.join(','))!
	sql.query('CREATE INDEX pair_idx ON parts(area,number)')!
	for clause, expected in {
		'ORDER BY number ASC NULLS FIRST FETCH FIRST 1 ROW ONLY':                                             [128]
		'ORDER BY number ASC NULLS FIRST FETCH FIRST 8 ROWS ONLY':                                            [
			128,
			129,
			130,
			131,
			132,
			133,
			134,
			135,
		]
		'ORDER BY number DESC NULLS LAST FETCH FIRST 8 ROWS ONLY':                                            [
			255,
			254,
			253,
			252,
			251,
			250,
			249,
			248,
		]
		'AND number>=32 AND number<96 ORDER BY number DESC NULLS LAST OFFSET 4 ROWS FETCH FIRST 8 ROWS ONLY': [
			219,
			218,
			217,
			216,
			215,
			214,
			213,
			212,
		]
		'AND id>=218 ORDER BY number ASC NULLS FIRST FETCH FIRST 1 ROW ONLY':                                 [218]
	} {
		stmt := 'SELECT id FROM parts WHERE area=1 ' + clause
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
