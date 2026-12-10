module pollysql

import os
import storage
import time
import vsql

fn test_returning_reads_affected_rows_and_preserves_rollback() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-returning-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query('CREATE TABLE sample (id BIGINT, price DECIMAL(8,2), PRIMARY KEY (id))')!
	mut rows := sql.query('INSERT INTO sample (id) VALUES (1), (2) RETURNING *')!
	first := rows.next() or { panic('missing inserted row') }
	assert first.get_int('ID')! == 1
	assert first.get_null('PRICE')!
	assert (rows.next() or { panic('missing second inserted row') }).get_int('ID')! == 2
	assert rows.next() == none

	sql.query('BEGIN')!
	rows = sql.query('UPDATE sample SET id = 10, price = 1.23 WHERE id = 1 RETURNING id, price + 0.02 AS total')!
	row := rows.next() or { panic('missing updated row') }
	assert row.get_int('ID')! == 10
	assert row.get_string('TOTAL')! == '1.25'
	rows = sql.query('UPDATE sample SET id = 10 WHERE id = 10 RETURNING id')!
	assert (rows.next() or { panic('missing unchanged matched row') }).get_int('ID')! == 10
	rows = sql.query('DELETE FROM sample WHERE id = 10 RETURNING id, price')!
	deleted := rows.next() or { panic('missing deleted row') }
	assert deleted.get_int('ID')! == 10
	assert deleted.get_string('PRICE')! == '1.23'
	sql.query('ROLLBACK')!

	mut rejected := false
	sql.query('DELETE FROM sample RETURNING id / (id - id) AS invalid') or {
		assert err.code() == vsql.sqlstate_to_int('22012')
		rejected = true
		vsql.Result{}
	}
	assert rejected
	rows = sql.query('DELETE FROM sample WHERE id = 99 RETURNING id')!
	assert rows.columns.len == 1
	assert rows.next() == none
	rows = sql.query('SELECT id FROM sample ORDER BY id')!
	for id in 1 .. 3 {
		assert (rows.next() or { panic('missing preserved row') }).get_int('ID')! == id
	}
	assert rows.next() == none
}
