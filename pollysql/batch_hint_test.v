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
	descriptions int
	ordered_plans int
	received_plans int
}

fn (mut probe BatchProbe) describe_scan(table vsql.Table, request vsql.ScanRequest) !string {
	probe.descriptions++
	return probe.PollyBackend.describe_scan(table, request)
}

fn (mut probe BatchProbe) plan_ordered_scan(table vsql.Table, request vsql.ScanRequest) !vsql.OrderedScanChoice {
	probe.ordered_plans++
	return probe.PollyBackend.plan_ordered_scan(table, request)
}

fn (mut probe BatchProbe) open_scan(table vsql.Table, request vsql.ScanRequest) !vsql.ScanCursor {
	if request.ordered_plan != none { probe.received_plans++ }
	probe.hint = request.batch_hint
	probe.first = 0
	spec := probe.PollyBackend.spec(table)!
	mut rows := probe.PollyBackend.open_row_scan(table, spec, request)!
	if mut rows is BatchedIndexScan {
		return &BatchProbeCursor{ probe: probe, scan: rows, table: table, spec: spec }
	}
	return error('expected batched index cursor')
}

struct BatchProbeCursor {
	table vsql.Table
	spec  storage.TypedTableSpec
mut:
	probe &BatchProbe
	scan  BatchedIndexScan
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

fn test_prepared_composite_bounds_are_rebound_for_each_execution() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-bind-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut setup := create_database(root, CreateOptions{})!
	setup.query_script('
		CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, number BIGINT);
		INSERT INTO parts VALUES (1,1,10),(2,1,11),(3,1,12),(4,2,10),(5,2,11),(6,2,12);
		CREATE INDEX pair_idx ON parts(area,number);
	')!
	setup.close()
	mut probe := &BatchProbe{ PollyBackend: open_repository_backend(root, 'main', 'main', '', false)! }
	mut sql := vsql.open_backend('POLLYDB', probe)!
	defer { sql.close() }
	probe.PollyBackend.connection = sql
	mut stmt := sql.prepare('SELECT id FROM parts WHERE :lo <= number AND area=:area AND number<:hi ORDER BY number DESC NULLS LAST FETCH FIRST 2 ROWS ONLY')!
	for area in [1, 2, 1] {
		mut rows := stmt.query({
			'area': vsql.new_bigint_value(area)
			'lo': vsql.new_integer_value(9+area)
			'hi': vsql.new_integer_value(11+area)
		})!
		mut ids := []int{}
		for row in rows {
			ids << row.get_int('ID')!
		}
		assert ids == if area == 1 { [2,1] } else { [6,5] }
		assert probe.hint == 2 && probe.first == 2
	}
	mut pg, count := sql.prepare_pg('SELECT id FROM parts WHERE $1=area AND number=$2')!
	assert count == 2
	sql.query('BEGIN')!
	for area in [2,1,3] {
		mut cursor := pg.query_cursor(vsql.pg_parameters([vsql.new_integer_value(area), vsql.new_bigint_value(11)]))!
		row,found := cursor.next()!
		assert found == (area < 3)
		if found {
			assert row.get_int('ID')! == 3 * area - 1
		}
		assert probe.first == if found { 1 } else { 0 }
		cursor.close()
	}
	sql.query('ROLLBACK')!
}

fn test_single_column_range_batch_stops_at_both_endpoints() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-scalar-batch-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut setup := create_database(root, CreateOptions{})!
	setup.query('CREATE TABLE scores (id BIGINT PRIMARY KEY, score BIGINT)')!
	mut values := []string{}
	for id in 0 .. 160 {
		values << '(${id},${id / 2})'
	}
	setup.query('INSERT INTO scores VALUES ' + values.join(','))!
	setup.query('CREATE INDEX by_score ON scores(score)')!
	setup.close()
	mut probe := &BatchProbe{ PollyBackend: open_repository_backend(root, 'main', 'main', '', false)! }
	mut sql := vsql.open_backend('POLLYDB', probe)!
	defer { sql.close() }
	probe.PollyBackend.connection = sql
	mut stmt := sql.prepare('SELECT score FROM scores WHERE :lo<score AND score<=:hi ORDER BY score DESC FETCH FIRST 8 ROWS ONLY')!
	for hi in [43, 41, 40, 39] {
		mut rows := stmt.query({'lo': vsql.new_bigint_value(40), 'hi': vsql.new_integer_value(hi)})!
		mut scores := []int{}
		for row in rows { scores << row.get_int('SCORE')! }
		expected := if hi == 43 { [43,43,42,42,41,41] } else if hi == 41 { [41,41] } else { []int{} }
		assert scores == expected
		assert probe.first == expected.len
		assert probe.hint == 8
	}
	mut page := sql.query('SELECT score FROM scores ORDER BY score DESC NULLS LAST FETCH FIRST 1 ROW ONLY')!
	assert (page.next() or { panic('missing maximum') }).get_int('SCORE')! == 79
	assert probe.first == 1
}

fn test_index_descriptions_and_order_choices_are_execution_scoped() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-plan-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut setup := create_database(root, CreateOptions{})!
	setup.query_script('
		CREATE TABLE scores (id BIGINT PRIMARY KEY, score BIGINT);
		INSERT INTO scores VALUES (1,5),(2,6),(3,7);
		CREATE INDEX by_score ON scores(score);
	')!
	setup.close()
	mut probe := &BatchProbe{ PollyBackend: open_repository_backend(root, 'main', 'main', '', false)! }
	mut sql := vsql.open_backend('POLLYDB', probe)!
	defer { sql.close() }
	probe.PollyBackend.connection = sql
	stmt := 'SELECT id FROM scores WHERE score=5'
	sql.query(stmt)!
	assert probe.descriptions == 0
	mut explanation := sql.query('EXPLAIN ' + stmt)!
	mut found := false
	for row in explanation {
		if row.get_string('EXPLAIN')!.contains('EQUALITY INDEX BY_SCORE') { found = true }
	}
	assert found && probe.descriptions == 1
	sql.query('EXPLAIN SELECT missing FROM scores WHERE score=5') or {}
	before := probe.descriptions
	mut simple := sql.query_cursor(stmt)!
	simple.next()!
	simple.close()
	assert probe.descriptions == before
	mut ordered := sql.prepare('SELECT id FROM scores WHERE score>=:bound ORDER BY score FETCH FIRST 1 ROW ONLY')!
	for n in [5,7,6] {
		mut rows := ordered.query({'bound': vsql.new_integer_value(n)})!
		assert (rows.next() or { panic('missing bound row') }).get_int('ID')! == n - 4
	}
	assert probe.descriptions == before
	assert probe.ordered_plans == 3 && probe.received_plans == 3
}

fn test_ordered_choice_reuse_requires_matching_read_snapshot_and_table() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-pinned-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut setup := create_database(root, CreateOptions{})!
	setup.query_script('
		CREATE TABLE scores (id BIGINT PRIMARY KEY, score BIGINT NOT NULL);
		INSERT INTO scores VALUES (1,5);
		CREATE INDEX by_score ON scores(score);
	')!
	setup.close()
	mut backend := open_repository_backend(root, 'main', 'main', '', false)!
	backend.begin_read()!
	defer { backend.rollback() }
	table := backend.tables()![0]
	spec := backend.spec(table)!
	request := vsql.ScanRequest{ order: [vsql.ScanOrder{ column: 'SCORE', nulls_first: true }] }
	selected := backend.plan_ordered_scan(table, request)!
	assert selected.description().contains('BY_SCORE')
	choice := selected as OrderedIndexChoice
	// Mark the plan so a fresh selection can be distinguished from reuse.
	marked := OrderedIndexChoice{ ...choice, scan: SqlIndexScan{ ...choice.scan, note: 'pinned' } }
	for i, candidate in [marked, OrderedIndexChoice{ ...marked, head: 'old' },
		OrderedIndexChoice{ ...marked, table: 'other' }] {
		req := vsql.ScanRequest{ ...request, ordered_plan: vsql.OrderedScanChoice(candidate) }
		scan := backend.execution_index_scan(spec, req) or { panic('missing ordered choice') }
		assert (scan.note == 'pinned') == (i == 0)
	}
	backend.rollback()
	backend.begin()!
	req := vsql.ScanRequest{ ...request, ordered_plan: vsql.OrderedScanChoice(marked) }
	scan := backend.execution_index_scan(spec, req) or { panic('missing transaction choice') }
	assert scan.note != 'pinned'
}

fn test_competing_sql_indexes_follow_bound_ranges_and_current_transaction() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-range-cost-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut setup := create_database(root, CreateOptions{})!
	setup.query('CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, score BIGINT, code BIGINT)')!
	mut values := []string{}
	for id in 0 .. 160 {
		area := if id < 159 { 1 } else { 2 }
		code := if id == 158 { 1 } else { 2 }
		values << '(${id},${area},${id},${code})'
	}
	setup.query('INSERT INTO parts VALUES ' + values.join(','))!
	setup.query_script('
		CREATE INDEX pair_idx ON parts(area,score);
		CREATE INDEX by_score ON parts(score);
		CREATE INDEX by_code ON parts(code);
	')!
	setup.close()
	mut probe := &BatchProbe{ PollyBackend: open_repository_backend(root, 'main', 'main', '', false)! }
	mut sql := vsql.open_backend('POLLYDB', probe)!
	defer { sql.close() }
	probe.PollyBackend.connection = sql
	mut stmt := sql.prepare('SELECT id FROM parts WHERE area=:needle AND code=:needle')!
	for n in [1, 2, 1] {
		mut rows := stmt.query({'needle':vsql.new_integer_value(n)})!
		assert (rows.next() or { panic('missing match') }).get_int('ID')! == 157+n
		assert rows.next() == none
		assert probe.first == 1
	}
	mut exact := sql.query('SELECT id FROM parts WHERE code=2 AND score>=159')!
	assert (exact.next() or { panic('missing range match') }).get_int('ID')! == 159
	assert probe.first == 1
	mut empty := sql.query('SELECT id FROM parts WHERE area=1 AND code=0')!
	assert empty.next() == none
	assert probe.first == 0
	mut ordered := sql.query('SELECT id FROM parts WHERE area=1 AND code=1 ORDER BY score DESC FETCH FIRST 1 ROW ONLY')!
	assert (ordered.next() or { panic('ordered scan lost match') }).get_int('ID')! == 158
	assert probe.received_plans == 1
	sql.query('BEGIN')!
	sql.query('UPDATE parts SET code=1 WHERE score>=155')!
	mut staged := stmt.query({'needle':vsql.new_integer_value(1)})!
	mut ids := []int{}
	for row in staged { ids << row.get_int('ID')! }
	assert ids == [155,156,157,158]
	assert probe.first == 5
	sql.query('ROLLBACK')!
	mut restored := stmt.query({'needle':vsql.new_integer_value(1)})!
	assert (restored.next() or { panic('missing restored match') }).get_int('ID')! == 158
	assert probe.first == 1
}
