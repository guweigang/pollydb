module pollysql

import os
import storage
import time
import vsql

fn test_insert_select_maps_positions_and_uses_the_transaction_snapshot() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-insert-select-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}

	sql.query_script("CREATE TABLE src (id BIGINT, body VARCHAR(20), PRIMARY KEY (id)); CREATE TABLE dest (id BIGINT, body VARCHAR(20), extra BIGINT, PRIMARY KEY (id)); INSERT INTO src VALUES (1, 'first'), (2, NULL), (3, 'third');")!
	sql.query('BEGIN')!
	sql.query("INSERT INTO src VALUES (4, 'staged')")!
	mut insert := sql.prepare('INSERT INTO dest (body, id) SELECT body AS repeated, id + :delta AS repeated FROM src WHERE id > 1 ORDER BY id DESC OFFSET 1 ROW FETCH FIRST 2 ROWS ONLY')!
	mut result := insert.query({
		'delta': vsql.new_integer_value(20)
	})!
	assert (result.next() or { panic('missing INSERT count') }).get_string('msg')! == 'INSERT 2'
	result = sql.query('SELECT id, body, extra FROM dest ORDER BY id')!
	first := result.next() or { panic('missing first selected row') }
	assert first.get_int('ID')! == 22
	assert first.get_null('BODY')!
	assert first.get_null('EXTRA')!
	second := result.next() or { panic('missing second selected row') }
	assert second.get_int('ID')! == 23
	assert second.get_string('BODY')! == 'third'
	assert result.next() == none
	sql.query('ROLLBACK')!
	result = sql.query('SELECT id FROM dest')!
	assert result.next() == none

	result = sql.query('INSERT INTO src SELECT id + 10, body FROM src')!
	assert (result.next() or { panic('missing self-copy count') }).get_string('msg')! == 'INSERT 3'
	result = sql.query('SELECT COUNT(*) AS row_count FROM src')!
	assert (result.next() or { panic('missing row count') }).get_int('ROW_COUNT')! == 6
}

fn test_insert_select_rejects_invalid_shape_and_duplicate_keys_atomically() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-insert-select-errors-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}

	sql.query_script('CREATE TABLE src (id BIGINT, PRIMARY KEY (id)); CREATE TABLE dest (id BIGINT, PRIMARY KEY (id)); INSERT INTO src VALUES (1), (2); INSERT INTO dest VALUES (2);')!
	for statement in [
		'INSERT INTO dest SELECT id, id FROM src WHERE id = 999',
		'INSERT INTO dest (id, id) SELECT id, id FROM src',
		'INSERT INTO dest SELECT id FROM src ORDER BY id',
	] {
		mut rejected := false
		sql.query(statement) or {
			rejected = true
			vsql.Result{}
		}
		assert rejected, statement
	}
	mut rows := sql.query('SELECT id FROM dest')!
	assert (rows.next() or { panic('missing original row') }).get_int('ID')! == 2
	assert rows.next() == none
}
