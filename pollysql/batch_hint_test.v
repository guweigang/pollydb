module pollysql

import os
import storage
import time
import vsql

// Observe the actual backend request and the materialized batch before SQL
// consumes it. This catches a missing hint even when results are correct.
@[heap]
struct BatchProbe {
	PollyBackend
mut:
	hint  int
	first int
}

fn (mut probe BatchProbe) open_scan(table vsql.Table, request vsql.ScanRequest) !vsql.ScanCursor {
	probe.hint = request.batch_hint
	probe.first = 0
	spec := probe.PollyBackend.spec(table)!
	mut rows := probe.PollyBackend.open_row_scan(table, spec, request)!
	if mut rows is CompositeRowScan {
		return &BatchProbeCursor{ probe: probe, scan: rows, table: table, spec: spec }
	}
	return error('expected composite index cursor')
}

struct BatchProbeCursor {
	table vsql.Table
	spec  storage.TypedTableSpec
mut:
	probe &BatchProbe
	scan  CompositeRowScan
}

fn (mut cursor BatchProbeCursor) next() !(vsql.BackendRow, bool) {
	row, found := cursor.scan.next_row()!
	if !found { return vsql.BackendRow{}, false }
	if cursor.probe.first == 0 {
		cursor.probe.first = cursor.scan.cursor.profile(0, 0, 0, 0).candidate_rows
	}
	return cursor.probe.PollyBackend.backend_row(cursor.table, cursor.spec, row)!, true
}

fn test_composite_scan_fetch_sizes_actual_first_batch() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-batch-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut setup := create_database(root, CreateOptions{})!
	setup.query('CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, number BIGINT)')!
	mut values := []string{}
	for i in 0 .. 96 {
		values << '(${i},1,${i})'
	}
	setup.query('INSERT INTO parts VALUES ' + values.join(','))!
	setup.query('CREATE INDEX pair_idx ON parts(area,number)')!
	setup.close()
	mut probe := &BatchProbe{ PollyBackend: open_repository_backend(root, 'main', 'main', '', false)! }
	mut sql := vsql.open_backend('POLLYDB', probe)!
	defer { sql.close() }
	probe.PollyBackend.connection = sql
	base := 'SELECT id FROM parts WHERE area=1 '
	mut result := sql.query(base + 'FETCH FIRST 1 ROW ONLY')!
	assert (result.next() or { panic('missing first row') }).get_int('ID')! == 0
	assert probe.first == 1
	assert probe.hint == 1
	mut stmt := sql.prepare(base + 'ORDER BY number DESC NULLS LAST OFFSET :skip_count ROWS FETCH FIRST :take_count ROWS ONLY')!
	for n in [1, 5, 70] {
		mut cursor := stmt.query_cursor({
			'skip_count': vsql.new_integer_value(2)
			'take_count': vsql.new_integer_value(n)
		})!
		for j in 0 .. n {
			row, found := cursor.next()!
			assert found && row.get_int('ID')! == 93 - j
		}
		cursor.close()
		assert probe.first == if n > 62 { 64 } else { n + 2 }
	}
	result = sql.query(base + 'OFFSET 9223372036854775807 ROWS FETCH FIRST 1 ROW ONLY')!
	assert result.next() == none
	assert probe.hint == 0 && probe.first == 64
	sql.query('BEGIN')!
	result = sql.query(base + 'AND id>=90 FETCH FIRST 1 ROW ONLY')!
	assert (result.next() or { panic('residual candidate cap') }).get_int('ID')! == 90
	assert probe.first == 1
	sql.query('ROLLBACK')!
	result = sql.query(base + 'ORDER BY id DESC FETCH FIRST 1 ROW ONLY')!
	assert (result.next() or { panic('missing top row') }).get_int('ID')! == 95
	assert probe.hint == 0 && probe.first == 64
}
