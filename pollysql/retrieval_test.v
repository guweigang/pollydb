module pollysql

import memory
import os
import storage
import time
import vsql

fn test_sql_fts_uses_covered_native_index_and_staged_snapshot_fallback() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-fts-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	spec := storage.TypedTableSpec.new(storage.TableDef.new('docs', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('body', .string_, false)!,
	], ['id'])!, [storage.SchemaIndexDef.fts('body_fts', 'body')!])!
	db.register_table(spec)!
	db.close()!
	mut connection := open(root, 'main', 'main')!
	connection.query_script("INSERT INTO docs VALUES (1, 'green apples'), (2, 'red pears');")!
	mut rows := connection.query("SELECT key_id FROM POLLY_FTS('DOCS','body_fts','green',10)")!
	assert (rows.next() or { panic('missing snapshot hit') }).get_int('KEY_ID')! == 1
	assert rows.next() == none
	connection.close()

	db = storage.open_database(root, 'main')!
	db.rebuild_fts_indexes_at_branch('main', ['docs'])!
	head := db.checkout('main')!
	db.create_branch('old', head.cid)!
	db.close()!
	connection = open(root, 'main', 'main')!
	defer {
		connection.close()
	}
	assert explain_has(mut connection, "SELECT key_id FROM POLLY_FTS('DOCS','body_fts','green',10)", 'FTS INDEX body_fts')!
	rows = connection.query("SELECT docs.id FROM POLLY_FTS('DOCS','body_fts','green',10) AS f JOIN docs ON docs.id=f.key_id")!
	assert (rows.next() or { panic('missing indexed join hit') }).get_int('ID')! == 1
	connection.query_script("BEGIN; UPDATE docs SET body='green pears' WHERE id=2; DELETE FROM docs WHERE id=1;")!
	rows = connection.query("SELECT key_id FROM POLLY_FTS('DOCS','body_fts','green',10)")!
	assert (rows.next() or { panic('missing staged FTS hit') }).get_int('KEY_ID')! == 2
	assert rows.next() == none
	connection.query('COMMIT')!
	assert explain_has(mut connection, "SELECT key_id FROM POLLY_FTS('DOCS','body_fts','green',10)", 'FTS SNAPSHOT SCAN')!
	rows = connection.query("SELECT key_id FROM POLLY_FTS('DOCS','body_fts','green',10)")!
	assert (rows.next() or { panic('missing fresh FTS hit') }).get_int('KEY_ID')! == 2
	mut historical := open(root, 'main', 'old')!
	defer {
		historical.close()
	}
	rows = historical.query("SELECT key_id FROM POLLY_FTS('DOCS','body_fts','green',10)")!
	assert (rows.next() or { panic('missing historical FTS hit') }).get_int('KEY_ID')! == 1
}

fn test_sql_markdown_selectors_use_native_index_and_recheck_multivalue_candidates() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-markdown-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.register_table(storage.TypedTableSpec.new(storage.TableDef.new('notes', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('body', .markdown_, true)!,
	], ['id'])!, [storage.SchemaIndexDef.markdown_value('heading_idx', 'body', 'heading_text:2')!])!)!
	db.close()!
	mut connection := open(root, 'main', 'main')!
	connection.query_script("INSERT INTO notes VALUES (1, '## Roadmap\n'), (2, '## Draft\n\n## Roadmap\n'), (3,NULL);")!
	mut rows := connection.query("SELECT markdown_selector(body,'heading_text:2') AS heading, markdown_metric(body,'headings') AS n FROM notes WHERE id=2")!
	doc := rows.next() or { panic('missing Markdown row') }
	assert doc.get_string('HEADING')! == 'Draft'
	assert doc.get_int('N')! == 2
	connection.close()
	db = storage.open_database(root, 'main')!
	db.rebuild_indexes_at_branch('main', ['notes'], storage.ChunkConfig.default())!
	db.close()!
	connection = open(root, 'main', 'main')!
	defer {
		connection.close()
	}
	stmt := "SELECT id FROM notes WHERE markdown_selector(body,'heading_text:2') LIKE 'Road%' AND id>0"
	assert explain_has(mut connection, stmt, 'MARKDOWN INDEX heading_idx')!
	rows = connection.query(stmt)!
	assert (rows.next() or { panic('missing Markdown index hit') }).get_int('ID')! == 1
	assert rows.next() == none
}

fn explain_has(mut connection vsql.Connection, statement string, expected string) !bool {
	mut rows := connection.query('EXPLAIN ' + statement)!
	for row in rows {
		if row.get_string('EXPLAIN')!.contains(expected) {
			return true
		}
	}
	return false
}

fn test_sql_ctes_and_having_support_aggregate_composition() ! {
	mut connection := create_database('', CreateOptions{ engine: .memory })!
	defer {
		connection.close()
	}
	connection.query_script('CREATE TABLE amounts (id BIGINT PRIMARY KEY, region BIGINT, n BIGINT); INSERT INTO amounts VALUES(1,1,3),(2,1,4),(3,2,8);')!
	mut rows := connection.query('
		WITH sums (region_id, amount) AS (
			SELECT region, SUM(n) FROM amounts GROUP BY region HAVING COUNT(*)>1
		), doubled AS (
			SELECT q.region_id AS id, q.amount*2 AS amount FROM sums AS q
		)
		SELECT id,amount FROM doubled
	')!
	result := rows.next() or { panic('missing grouped result') }
	assert result.get_int('ID')! == 1
	assert result.get('AMOUNT')!.fixed_point_text() == '14'
	assert rows.next() == none
	rows = connection.query('SELECT COUNT(*) AS n FROM amounts HAVING SUM(n) + COUNT(*) > 15')!
	assert (rows.next() or { panic('missing implicit group') }).get_int('N')! == 3
	connection.query_script('CREATE VIEW grouped AS WITH q AS (SELECT id FROM amounts) SELECT id FROM q;')!
	rows = connection.query('SELECT id FROM grouped ORDER BY id')!
	assert (rows.next() or { panic('missing view CTE row') }).get_int('ID')! == 1
}

fn test_sql_window_ranking_keeps_peers_and_partitions() ! {
	mut connection := create_database('', CreateOptions{ engine: .memory })!
	defer {
		connection.close()
	}
	connection.query_script('CREATE TABLE marks (id BIGINT PRIMARY KEY, section BIGINT, score BIGINT); INSERT INTO marks VALUES(1,1,9),(2,1,9),(3,1,5),(4,2,NULL),(5,2,7);')!
	mut rows := connection.query('
		SELECT id,
			ROW_NUMBER() OVER (PARTITION BY section ORDER BY score DESC,id) AS rn,
			RANK() OVER (PARTITION BY section ORDER BY score DESC) AS r,
			DENSE_RANK() OVER (PARTITION BY section ORDER BY score DESC) AS d
		FROM marks ORDER BY id
	')!
	mut values := [][]int{}
	for row in rows {
		values << [row.get_int('ID')!, row.get_int('RN')!, row.get_int('R')!, row.get_int('D')!]
	}
	assert values == [[1, 1, 1, 1], [2, 2, 1, 1], [3, 3, 3, 2], [4, 1, 1, 1], [5, 2, 2, 2]]
}

fn test_sql_history_and_composite_index_survive_reopen() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-history-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut connection := create_database(root, CreateOptions{})!
	connection.query_script('
		CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, number BIGINT);
		INSERT INTO parts VALUES (1,3,4),(2,3,5),(3,4,4);
		CREATE INDEX pair_idx ON parts(area,number);
	')!
	mut commits := connection.query("SELECT commit_cid FROM POLLY_LOG('main',1)")!
	first := (commits.next() or { panic('missing branch head') }).get_string('COMMIT_CID')!
	connection.close()
	connection = open(root, 'main', 'main')!
	defer {
		connection.close()
	}
	filter := 'SELECT id FROM parts WHERE area=3 AND number=4'
	assert explain_has(mut connection, filter, 'COMPOSITE INDEX PAIR_IDX')!
	mut rows := connection.query(filter)!
	assert (rows.next() or { panic('missing composite index hit') }).get_int('ID')! == 1
	assert rows.next() == none
	connection.query_script('UPDATE parts SET number=4 WHERE id=2; DELETE FROM parts WHERE id=3;')!
	rows = connection.query('SELECT id FROM parts WHERE area=3 AND number=4 ORDER BY id')!
	assert (rows.next() or { panic('missing original row') }).get_int('ID')! == 1
	assert (rows.next() or { panic('missing reindexed row') }).get_int('ID')! == 2
	assert rows.next() == none
	rows = connection.query("SELECT id,number FROM parts AS OF COMMIT '${first}' WHERE id=2")!
	assert (rows.next() or { panic('missing historical row') }).get_int('NUMBER')! == 5
	commits = connection.query("SELECT commit_cid FROM POLLY_LOG('main',1)")!
	last := (commits.next() or { panic('missing current branch head') }).get_string('COMMIT_CID')!
	rows = connection.query("SELECT operation FROM POLLY_DIFF('parts','${first}','${last}') ORDER BY row_key_hex")!
	assert (rows.next() or { panic('missing update in diff') }).get_string('OPERATION')! == 'UPDATE'
	assert (rows.next() or { panic('missing deletion in diff') }).get_string('OPERATION')! == 'DELETE'
	assert rows.next() == none
}

fn test_sql_vector_search_and_hybrid_candidate_fusion() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-vector-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.register_table(storage.TypedTableSpec.new(storage.TableDef.new('docs', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('body', .string_, false)!,
	], ['id'])!, [storage.SchemaIndexDef.fts('body_fts', 'body')!])!)!
	db.close()!
	mut connection := open(root, 'main', 'main')!
	connection.query_script("INSERT INTO docs VALUES(1,'apple'),(2,'apple boat'),(3,'sailboat');")!
	connection.close()
	db = storage.open_database(root, 'main')!
	for id, vector in [
		[f32(1), 0],
		[f32(0.8), 0.2],
		[f32(0), 1],
	] {
		db.upsert_markdown_embedding_targets_for_source('main', 'docs', (id + 1).str().bytes(), 'body', [
			memory.MarkdownEmbeddingTarget{
				id:     'target-${id + 1}'
				text:   'fragment ${id + 1}'
				anchor: '/doc/${id + 1}'
			},
		], [vector])!
	}
	db.close()!
	connection = open(root, 'main', 'main')!
	defer {
		connection.close()
	}
	mut rows := connection.query("SELECT key_id,anchor FROM POLLY_VECTOR('docs','body','[1,0]',2)")!
	first := rows.next() or { panic('missing vector hit') }
	assert first.get_int('KEY_ID')! == 1
	assert first.get_string('ANCHOR')! == '/doc/1'
	assert (rows.next() or { panic('missing second vector hit') }).get_int('KEY_ID')! == 2
	assert rows.next() == none
	rows = connection.query("SELECT key_id FROM POLLY_HYBRID('docs','body_fts','apple','[0,1]',3)")!
	mut ids := []int{}
	for row in rows {
		ids << row.get_int('KEY_ID')!
	}
	assert ids.sorted() == [1, 2, 3]
}

fn test_composite_prefix_range_and_residual_fetch() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-range-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut sql := create_database(root, CreateOptions{})!
	defer {
		sql.close()
	}
	sql.query_script('
		CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, number BIGINT, flag BIGINT);
		INSERT INTO parts VALUES (1,3,4,0),(2,3,5,0),(3,3,5,1),(4,3,6,1),(5,3,NULL,0),(6,4,5,1);
		CREATE INDEX pair_idx ON parts(area,number);
	')!
	base := 'SELECT id FROM parts WHERE '
	for predicate, expected in {
		'area=3': [1,2,3,4,5]
		'area=3 AND number>=5 AND number<6': [2,3]
		'4<number AND area=3 AND 6>=number': [2,3,4]
		'area=3 AND number<=4': [1]
		'area=3 AND number>4 AND number>5': [4]
		'area=3 AND number>5 AND number<=5': []int{}
		'area=3 AND area=4': []int{}
	} {
		assert explain_has(mut sql, base + predicate, 'COMPOSITE INDEX PAIR_IDX')!, predicate
		mut rows := sql.query(base + predicate + ' ORDER BY id')!
		mut ids := []int{}
		for row in rows {
			ids << row.get_int('ID')!
		}
		assert ids == expected, predicate
	}
	for predicate in ['number=5', 'area=3 OR number=5', 'area>3'] {
		assert !explain_has(mut sql, base + predicate, 'COMPOSITE INDEX')!
	}
	mut rows := sql.query(base + 'area=3 AND flag=1 OFFSET 1 ROW FETCH FIRST 1 ROW ONLY')!
	assert (rows.next() or { panic('residual stopped too early') }).get_int('ID')! in [3,4]
	assert rows.next() == none
	sql.query_script('BEGIN; UPDATE parts SET number=7 WHERE id=1;')!
	rows = sql.query(base + 'area=3 AND number>=7')!
	assert (rows.next() or { panic('missing staged row') }).get_int('ID')! == 1
	assert rows.next() == none
	sql.query('ROLLBACK')!
	rows = sql.query(base + 'area=3 AND number>=7')!
	assert rows.next() == none
}

fn test_composite_ordered_scan_and_sort_fallback() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-order-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut sql := create_database(root, CreateOptions{})!
	defer {
		sql.close()
	}
	sql.query_script('
		CREATE TABLE parts (id BIGINT PRIMARY KEY, area BIGINT, number BIGINT, flag BIGINT);
		INSERT INTO parts VALUES (1,3,4,1),(2,3,5,0),(3,3,5,1),(4,3,6,0),(5,3,NULL,1),(6,4,5,1);
		CREATE INDEX triple_idx ON parts(area,number,id);
	')!
	base := 'SELECT id, number AS n FROM parts WHERE area=3 '
	for clause, expected in {
		'ORDER BY number ASC NULLS FIRST, id ASC': [5,1,2,3,4]
		'ORDER BY n DESC NULLS LAST, id DESC': [4,3,2,1,5]
		'ORDER BY area ASC, 2 DESC NULLS LAST, id DESC': [4,3,2,1,5]
		'AND number>=4 ORDER BY number DESC NULLS FIRST, id DESC FETCH FIRST 2 ROWS ONLY': [4,3]
		'AND flag=1 ORDER BY number DESC NULLS LAST OFFSET 1 ROW FETCH FIRST 1 ROW ONLY': [1]
		'AND number=5 ORDER BY id DESC': [3,2]
	} {
		assert explain_has(mut sql, base + clause, 'COMPOSITE INDEX TRIPLE_IDX ORDERED')!, clause
		assert !explain_has(mut sql, base + clause, 'ORDER BY')!, clause
		mut rows := sql.query(base + clause)!
		mut ids := []int{}
		for row in rows {
			ids << row.get_int('ID')!
		}
		assert ids == expected, clause
	}
	for clause, expected in {
		'ORDER BY number ASC NULLS LAST, id ASC': [1,2,3,4,5]
		'ORDER BY number DESC NULLS LAST, id ASC': [4,2,3,1,5]
		'ORDER BY id DESC': [5,4,3,2,1]
		'ORDER BY id+1': [1,2,3,4,5]
	} {
		assert explain_has(mut sql, base + clause, 'ORDER BY')!, clause
		mut rows := sql.query(base + clause)!
		mut ids := []int{}
		for row in rows {
			ids << row.get_int('ID')!
		}
		assert ids == expected, clause
	}
	sql.query_script('BEGIN; UPDATE parts SET number=7 WHERE id=1;')!
	mut rows := sql.query(base + 'ORDER BY number DESC NULLS LAST FETCH FIRST 1 ROW ONLY')!
	assert (rows.next() or { panic('missing staged row') }).get_int('ID')! == 1
	sql.query('ROLLBACK')!
}

fn test_sql_integer_range_and_ordered_scan() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-scalar-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := create_database(root, CreateOptions{})!
	defer { sql.close() }
	sql.query_script('
		CREATE TABLE parts (id BIGINT PRIMARY KEY, score BIGINT, flag BIGINT);
		INSERT INTO parts VALUES (1,8,1),(2,4,1),(3,6,0),(4,6,1),(5,NULL,0),(6,10,0);
		CREATE INDEX by_score ON parts(score);
	')!
	base := 'SELECT id, score AS n FROM parts '
	for clause, expected in {
		'ORDER BY score ASC NULLS FIRST FETCH FIRST 2 ROWS ONLY': [5,2]
		'ORDER BY n DESC NULLS LAST FETCH FIRST 2 ROWS ONLY': [6,1]
		'WHERE score>=4 AND 8>score ORDER BY score ASC NULLS LAST': [2,3,4]
		'WHERE 4<score AND score<=8 ORDER BY 2 DESC NULLS FIRST': [1,4,3]
		'WHERE score<8 AND score<6 ORDER BY n': [2]
		'WHERE score>6 AND score<=6 ORDER BY score': []int{}
		'WHERE score>2 AND score>=8 ORDER BY score': [1,6]
		'WHERE score>=4 AND flag=1 ORDER BY score DESC NULLS LAST OFFSET 1 ROW FETCH FIRST 1 ROW ONLY': [4]
	} {
		kind := if clause.starts_with('WHERE') { 'RANGE' } else { 'FULL' }
		assert explain_has(mut sql, base + clause, kind + ' INDEX BY_SCORE ORDERED')!, clause
		assert !explain_has(mut sql, base + clause, 'ORDER BY')!, clause
		mut rows := sql.query(base + clause)!
		mut ids := []int{}
		for row in rows { ids << row.get_int('ID')! }
		assert ids == expected, clause
	}
	for clause in ['ORDER BY score NULLS LAST', 'ORDER BY score DESC NULLS FIRST', 'WHERE score>0 ORDER BY score,id'] {
		assert explain_has(mut sql, base + clause, 'ORDER BY')!, clause
	}
	assert explain_has(mut sql, base + 'WHERE score=6', 'EQUALITY INDEX BY_SCORE')!
	assert explain_has(mut sql, base + 'WHERE score>6', 'RANGE INDEX BY_SCORE')!
	for op, edge in {'>':i64(max_i64),'<':i64(min_i64)} {
		mut stmt := sql.prepare(base + 'WHERE score ' + op + ' :edge')!
		mut rows := stmt.query({'edge':vsql.new_bigint_value(edge)})!
		assert rows.next() == none
	}
	sql.query_script('BEGIN; UPDATE parts SET score=12 WHERE id=2; DELETE FROM parts WHERE id=6;')!
	mut rows := sql.query(base + 'WHERE score>8 ORDER BY score DESC')!
	assert (rows.next() or { panic('missing staged row') }).get_int('ID')! == 2
	assert rows.next() == none
	sql.query('ROLLBACK')!
	rows = sql.query(base + 'WHERE score>8 ORDER BY score DESC')!
	assert (rows.next() or { panic('missing restored row') }).get_int('ID')! == 6
	assert rows.next() == none
}

fn test_explain_costs_covering_and_competing_composite_indexes() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-cost-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('events', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('grp', .i64_, false)!,
		storage.ColumnDef.new('score', .i64_, false)!,
		storage.ColumnDef.new('code', .i64_, false)!,
	], ['id'])!
	indexes := [
		storage.SchemaIndexDef.new('by_grp','grp')!,
		storage.SchemaIndexDef.covering('by_score','score')!,
		storage.SchemaIndexDef{ name:'grp_code', column:'grp', key_columns:['grp','code'] },
		storage.SchemaIndexDef{ name:'grp_score', column:'grp', key_columns:['grp','score'] },
	]
	db.register_table(storage.TypedTableSpec.new(table,indexes)!)!
	session := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for i in 0 .. 12 {
		mut row := storage.TypedRowData.new()
		row.set('id',i64(i))
		row.set('grp',if i < 2 { i64(1) } else { i64(2) })
		row.set('score',i64(i/3))
		row.set('code',i64(1))
		writes.put('events',i.str().bytes(),row)
	}
	session.apply_write_set(mut db,writes,storage.ChunkConfig.default(),storage.CommitMeta{})!
	db.close()!
	mut sql := open(root,'main','main')!
	defer { sql.close() }
	base := 'SELECT id FROM events WHERE '
	assert explain_has(mut sql,'SELECT score FROM events WHERE grp=1 AND score>=0 AND score<1','grp_score ENTRIES 2 BASE LOOKUPS 0')!
	assert explain_has(mut sql,'SELECT score FROM events WHERE grp=1 AND score>=0 AND score<1 ORDER BY score DESC','grp_score ORDERED DESC ENTRIES 2 BASE LOOKUPS 0')!
	// Three covering entries cost less than two entries plus two lookups.
	assert explain_has(mut sql,base+'grp=1 AND score>=0 AND score<1','by_score ENTRIES 3 BASE LOOKUPS 0')!
	assert explain_has(mut sql,base+'grp=2 AND code=1 AND score=0','grp_score ENTRIES 1 BASE LOOKUPS 1')!
	assert explain_has(mut sql,base+'grp=2 AND code=1 AND score=0 ORDER BY score','grp_score ORDERED ASC ENTRIES 1 BASE LOOKUPS 1')!
	mut rows := sql.query(base+'grp=2 AND code=1 AND score=0')!
	assert (rows.next() or {panic('missing selective hit')}).get_int('ID')! == 2
	assert rows.next() == none
}

fn test_primary_reads_require_complete_scans_and_follow_native_roots() ! {
	root := os.join_path(os.temp_dir(), 'primary-read-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('items', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('qty', .i64_, false)!,
		storage.ColumnDef.new('body', .string_, false)!,
	], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [])!)!
	session := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for i in 1 .. 4 {
		mut row := storage.TypedRowData.new()
		row.set('id', i64(i))
		row.set('qty', i64(i * 10))
		row.set('body', 'wide'.repeat(100))
		writes.put('items', i.str().bytes(), row)
	}
	session.apply_write_set(mut db, writes, storage.ChunkConfig.default(), storage.CommitMeta{})!
	db.close()!
	mut sql := open(root,'main','main')!
	defer { sql.close() }
	query := 'SELECT qty FROM items WHERE id=1'
	note := 'PRIMARY KEY LOOKUP'
	assert !explain_has(mut sql, query, note)!
	mut rows := sql.query(query + ' FETCH FIRST 1 ROW ONLY')!
	assert (rows.next() or { panic('missing limited row') }).get_int('QTY')! == 10
	assert !explain_has(mut sql, query, note)!
	mut cursor := sql.query_cursor(query)!
	_, found := cursor.next()!
	assert found
	cursor.close()
	assert !explain_has(mut sql, query, note)!
	rows = sql.query(query)!
	assert (rows.next() or { panic('missing cold row') }).get_int('QTY')! == 10
	assert rows.next() == none
	assert explain_has(mut sql, query, note)!
	mut stmt := sql.prepare('SELECT qty FROM items WHERE id=:id AND qty>=20')!
	for id in [1,2,4,3,-1] {
		rows = stmt.query({'id': vsql.new_integer_value(id)})!
		if id in [2,3] {
			assert (rows.next() or { panic('missing rebound row') }).get_int('QTY')! == id*10
		}
		assert rows.next() == none
	}
	db = storage.open_database(root, 'main')!
	later := db.open_session('main')!
	mut duplicate := storage.TypedRowData.new()
	duplicate.set('id', i64(1))
	duplicate.set('qty', i64(99))
	duplicate.set('body', 'native')
	later.put_row(mut db, 'items', 'z|opaque'.bytes(), duplicate, storage.ChunkConfig.default(), storage.CommitMeta{})!
	db.close()!
	assert !explain_has(mut sql, query, note)!
	for _ in 0 .. 2 {
		rows = sql.query(query)!
		mut values := []int{}
		for row in rows { values << row.get_int('QTY')! }
		assert values == [10,99]
		assert !explain_has(mut sql, query, note)!
	}
}

fn test_composite_primary_lookup_rechecks_residuals_and_transaction_changes() ! {
	root := os.join_path(os.temp_dir(), 'composite-primary-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := create_database(root, CreateOptions{})!
	defer { sql.close() }
	sql.query_script('CREATE TABLE pairs (a BIGINT, b BIGINT, qty BIGINT, PRIMARY KEY(a,b)); BEGIN; INSERT INTO pairs VALUES (1,2,3),(2,1,4);')!
	note := 'PRIMARY KEY LOOKUP'
	query := 'SELECT qty FROM pairs WHERE b=2 AND a=1'
	assert explain_has(mut sql, query, note)!
	assert !explain_has(mut sql,'SELECT qty FROM pairs WHERE b=2',note)!
	mut rows := sql.query(query + ' AND qty=4')!
	assert rows.next() == none
	rows = sql.query(query)!
	assert (rows.next() or { panic('missing composite key') }).get_int('QTY')! == 3
	sql.query('UPDATE pairs SET qty=7 WHERE a=1 AND b=2')!
	assert explain_has(mut sql, query, note)!
	rows = sql.query(query)!
	assert (rows.next() or { panic('missing updated row') }).get_int('QTY')! == 7
	assert rows.next() == none
	assert explain_has(mut sql, query, note)!
	sql.query('INSERT INTO pairs VALUES (1,2,8) ON CONFLICT (a,b) DO UPDATE SET qty=excluded.qty')!
	assert explain_has(mut sql, query, note)!
	rows = sql.query(query)!
	assert (rows.next() or { panic('missing upsert') }).get_int('QTY')! == 8
	assert rows.next() == none
	sql.query('DELETE FROM pairs WHERE b=2 AND a=1')!
	assert explain_has(mut sql, query, note)!
	rows = sql.query(query)!
	assert rows.next() == none
	assert explain_has(mut sql, query, note)!
	sql.query('UPDATE pairs SET b=5 WHERE a=2 AND b=1')!
	assert !explain_has(mut sql, query, note)!
	sql.query('ROLLBACK')!
	rows = sql.query(query)!
	assert rows.next() == none
}

fn test_primary_lookup_invalidated_by_cascaded_key_change() ! {
	root := os.join_path(os.temp_dir(), 'cascade-primary-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := create_database(root, CreateOptions{})!
	defer { sql.close() }
	sql.query_script('CREATE TABLE links (id BIGINT PRIMARY KEY, code BIGINT UNIQUE, FOREIGN KEY (id) REFERENCES links(code) ON UPDATE CASCADE); BEGIN; INSERT INTO links VALUES (1,1),(2,2);')!
	query := 'SELECT code FROM links WHERE id=3'
	assert explain_has(mut sql, query, 'PRIMARY KEY LOOKUP')!
	sql.query('UPDATE links SET code=3 WHERE id=1')!
	for _ in 0 .. 2 {
		assert !explain_has(mut sql, query, 'PRIMARY KEY LOOKUP')!
		mut rows := sql.query(query)!
		assert (rows.next() or { panic('missing cascaded row') }).get_int('CODE')! == 3
		assert rows.next() == none
	}
	sql.query('ROLLBACK')!
}
