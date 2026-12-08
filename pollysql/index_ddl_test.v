module pollysql

import os
import storage
import time
import vsql

fn test_index_ddl_backfills_and_commits_with_branch_data() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-index-ddl-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}

	sql.query_script('CREATE TABLE reading (id BIGINT, score BIGINT, PRIMARY KEY (id)); INSERT INTO reading VALUES (1, 7), (2, 7), (3, 9);')!
	db = storage.open_database(root, 'main')!
	old := db.checkout('main')!
	db.create_branch('before-index', old.cid)!
	db.close()!

	sql.query_script('BEGIN; INSERT INTO reading VALUES (4, 7); CREATE INDEX by_score ON reading (score); UPDATE reading SET score = 8 WHERE id = 2;')!
	mut rows := sql.query('SELECT id FROM reading WHERE score = 7 ORDER BY id')!
	assert (rows.next() or { panic('missing backfilled row') }).get_int('ID')! == 1
	assert (rows.next() or { panic('missing row staged before CREATE INDEX') }).get_int('ID')! == 4
	assert rows.next() == none
	db = storage.open_database(root, 'main')!
	assert db.table_spec('READING')!.indexes.len == 0
	assert db.checkout('main')!.cid == old.cid
	db.close()!
	sql.query('COMMIT')!

	db = storage.open_database(root, 'main')!
	spec := db.table_spec('READING')!
	assert spec.index_names() == ['BY_SCORE']
	index := spec.indexes[0]
	assert index.column == 'SCORE'
	main := db.open_session('main')!
	assert main.equality_index_ready(mut db, spec, index)!
	hits := main.lookup_index(mut db, 'READING', 'BY_SCORE', i64(7), 0)!
	assert hits.map(it.primary_key.bytestr()).sorted() == ['1', '4']
	before := db.open_session('before-index')!
	assert !before.equality_index_ready(mut db, spec, index)!
	db.close()!

	mut old_sql := open(root, 'main', 'before-index')!
	rows = old_sql.query('SELECT COUNT(*) AS hit_count FROM reading WHERE score = 7')!
	assert (rows.next() or { panic('missing historical branch count') }).get_int('HIT_COUNT')! == 2
	old_sql.close()

	sql.query_script('BEGIN; DROP INDEX by_score; CREATE INDEX by_score ON reading (id); ROLLBACK;')!
	db = storage.open_database(root, 'main')!
	assert db.table_spec('READING')!.indexes[0].column == 'SCORE'
	db.close()!
	sql.query('DROP INDEX by_score')!
	db = storage.open_database(root, 'main')!
	assert db.table_spec('READING')!.indexes.len == 0
	db.close()!

	rows = sql.query('SELECT COUNT(*) AS hit_count FROM reading WHERE score = 7')!
	assert (rows.next() or { panic('missing count after DROP INDEX') }).get_int('HIT_COUNT')! == 2
}

fn test_index_ddl_is_schema_scoped_and_detects_catalog_conflicts() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-index-ddl-conflict-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	mut second := open(root, 'main', 'main')!
	defer {
		second.close()
	}

	sql.query_script('BEGIN; CREATE SCHEMA work_area; CREATE TABLE work_area.notes (id BIGINT, PRIMARY KEY (id)); CREATE INDEX "by_id" ON work_area.notes (id); CREATE TABLE notes (id BIGINT, PRIMARY KEY (id)); CREATE INDEX "by_id" ON notes (id); COMMIT;')!
	db = storage.open_database(root, 'main')!
	assert db.table_spec('WORK_AREA.NOTES')!.index_names() == ['by_id']
	assert db.table_spec('NOTES')!.index_names() == ['by_id']
	db.close()!
	sql.query_script('BEGIN; DROP INDEX work_area."by_id"; CREATE INDEX staged_index ON work_area.notes (id);')!
	second.query('DROP INDEX "by_id"')!
	mut rejected := false
	sql.query('COMMIT') or {
		assert err.code() == 40001, err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	sql.query('ROLLBACK')!
	db = storage.open_database(root, 'main')!
	assert db.table_spec('WORK_AREA.NOTES')!.index_names() == ['by_id']
	assert db.table_spec('NOTES')!.indexes.len == 0
	db.close()!
}
