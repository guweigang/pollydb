module pollysql

import os
import storage
import time
import vsql

fn test_sql_view_uses_definition_schema_and_branch_snapshot() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-view-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	sql.query_script("CREATE SCHEMA sales; CREATE SCHEMA reports; CREATE TABLE sales.items (id BIGINT, label VARCHAR(50), PRIMARY KEY (id)); INSERT INTO sales.items VALUES (1, 'before');")!
	db = storage.open_database(root, 'main')!
	base := db.checkout('main')!
	db.create_branch('earlier', base.cid)!
	db.close()!

	sql.query_script("BEGIN; SET SCHEMA 'SALES'; CREATE VIEW reports.labels (item_id, title) AS /* retained source */ SELECT id, label || ' 中文; it''s current' FROM items; SET SCHEMA 'PUBLIC'; CREATE VIEW active_labels AS SELECT item_id, title FROM reports.labels WHERE item_id > 0; UPDATE sales.items SET label = 'main' WHERE id = 1;")!
	mut other := open(root, 'main', 'main')!
	view_error := other.query('SELECT * FROM active_labels') or { vsql.Result{} }
	assert view_error.columns.len == 0
	other.close()
	mut rows := sql.query('SELECT active_labels.title FROM active_labels WHERE item_id = 1')!
	assert (rows.next() or { panic('missing staged row in view') }).get_string('TITLE')! == "main 中文; it's current"
	assert rows.next() == none
	sql.query('COMMIT')!
	sql.close()

	sql = open(root, 'main', 'main')!
	rows = sql.query('SELECT * FROM reports.labels')!
	row := rows.next() or { panic('missing view row after reopen') }
	assert row.get_int('ITEM_ID')! == 1
	assert row.get_string('TITLE')! == "main 中文; it's current"
	sql.close()
	sql = open(root, 'main', 'earlier')!
	rows = sql.query('SELECT title FROM active_labels')!
	assert (rows.next() or { panic('missing row from earlier branch') }).get_string('TITLE')! == "before 中文; it's current"
	sql.close()
}

fn test_sql_view_dependencies_and_cascade_are_transactional() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-view-dependencies-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script('CREATE SCHEMA sales; CREATE TABLE sales.items (id BIGINT, PRIMARY KEY (id)); INSERT INTO sales.items VALUES (1); CREATE VIEW first_view AS SELECT id FROM sales.items; CREATE VIEW next_view AS SELECT id FROM first_view;')!
	for statement in ['DROP TABLE sales.items', 'DROP VIEW first_view RESTRICT',
		'DROP SCHEMA sales RESTRICT'] {
		mut rejected := false
		sql.query(statement) or {
			assert err.code() == vsql.sqlstate_to_int('2BP01'), err.msg()
			rejected = true
			vsql.Result{}
		}
		assert rejected, statement
	}

	sql.query_script('BEGIN; DROP VIEW first_view CASCADE; DROP TABLE sales.items; ROLLBACK;')!
	mut rows := sql.query('SELECT id FROM next_view')!
	assert (rows.next() or { panic('missing view restored after rollback') }).get_int('ID')! == 1
	sql.query('DROP SCHEMA sales CASCADE')!
	for name in ['first_view', 'next_view'] {
		mut rejected := false
		sql.query('SELECT * FROM ${name}') or {
			assert err.code() == vsql.sqlstate_to_int('42P01'), err.msg()
			rejected = true
			vsql.Result{}
		}
		assert rejected, name
	}
	db = storage.open_database(root, 'main')!
	session := db.open_session('main')!
	assert session.sql_view('PUBLIC', 'FIRST_VIEW') == none
	assert session.sql_view('PUBLIC', 'NEXT_VIEW') == none
	db.close()!
}

fn test_create_view_validates_query_and_namespace_without_scanning() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-view-validation-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script('CREATE TABLE source_rows (id BIGINT, PRIMARY KEY (id)); CREATE TABLE unrelated (missing_column BIGINT, PRIMARY KEY (missing_column));')!
	for statement in [
		'CREATE VIEW source_rows AS SELECT * FROM source_rows',
		'CREATE VIEW invalid AS SELECT id FROM source_rows WHERE missing_column = 0',
		'CREATE VIEW invalid AS SELECT id FROM source_rows WHERE id = :id',
		'CREATE VIEW invalid (a, b) AS SELECT id FROM source_rows',
	] {
		mut rejected := false
		sql.query(statement) or {
			rejected = true
			vsql.Result{}
		}
		assert rejected, statement
	}
	sql.query('CREATE VIEW live_rows AS SELECT id FROM source_rows')!
	mut rejected := false
	sql.query('CREATE TABLE live_rows (id BIGINT, PRIMARY KEY (id))') or {
		rejected = true
		vsql.Result{}
	}
	assert rejected
	rows := sql.query('SELECT * FROM live_rows')!
	assert rows.columns.len == 1
}

fn test_view_query_groups_filtered_join_rows() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-view-joins-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script("CREATE TABLE orders (id BIGINT, region_id BIGINT, amount BIGINT, PRIMARY KEY (id)); CREATE TABLE regions (id BIGINT, label VARCHAR(30), PRIMARY KEY (id)); INSERT INTO orders VALUES (1, 10, 1), (2, 10, 17), (3, 10, 24), (4, 20, 50); INSERT INTO regions VALUES (10, 'east'), (20, 'west'); CREATE VIEW totals AS SELECT regions.label AS location, SUM(orders.amount) AS total FROM orders INNER JOIN regions ON orders.region_id = regions.id WHERE orders.amount > 1 GROUP BY regions.label;")!
	mut rows := sql.query("SELECT location,total FROM totals WHERE location = 'east'")!
	row := rows.next() or { panic('missing grouped view row') }
	assert row.get_string('LOCATION')! == 'east'
	assert row.get_string('TOTAL')! == '41'
	assert rows.next() == none
}
