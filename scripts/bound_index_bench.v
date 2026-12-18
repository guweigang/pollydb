module main

import os
import pollysql
import time
import vsql

fn main() {
	benchmark() or { panic(err) }
}

fn benchmark() ! {
	root := os.join_path(os.temp_dir(), 'bound-index-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := pollysql.create_database(root, pollysql.CreateOptions{})!
	defer { sql.close() }
	sql.query('CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, number BIGINT, code BIGINT)')!
	for area in 0 .. 4 {
		mut values := []string{}
		for number in 0 .. 128 {
			id := area * 128 + number
			values << '(${id},${area},${number},${1000 + id})'
		}
		sql.query('INSERT INTO parts VALUES ' + values.join(','))!
	}
	sql.query_script('CREATE INDEX pair_idx ON parts(area,number); CREATE INDEX code_idx ON parts(code);')!
	for i, predicate in [
		'code=:code',
		'area=:area AND number=:num',
		'area=:area AND number>=:num ORDER BY number ASC NULLS FIRST FETCH FIRST 4 ROWS ONLY',
	] {
		mut stmt := sql.prepare('SELECT id FROM parts WHERE ' + predicate)!
		mut samples := []i64{}
		for run in 0 .. 34 {
			area := run % 4
			num := (run * 17) % 124
			first := area * 128 + num
			params := if i == 0 {
				{
					'code': vsql.new_bigint_value(first + 1000)
				}
			} else {
				{
					'area': vsql.new_bigint_value(area)
					'num':  vsql.new_integer_value(num)
				}
			}
			timer := time.new_stopwatch()
			mut rows := stmt.query(params)!
			mut count := 0
			for row in rows {
				assert row.get_int('ID')! == first + count
				count++
			}
			if run >= 3 { samples << timer.elapsed().microseconds() }
			assert count == if i == 2 { 4 } else { 1 }
		}
		samples.sort()
		println('${predicate} p50=${samples[15]}us p95=${samples[29]}us')
	}
}
