module pollysql

import os
import storage
import time
import vsql

fn test_sql_defaults_are_applied_by_dml_without_overwriting_explicit_nulls() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-defaults-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	sql.query("CREATE TABLE stock (id BIGINT PRIMARY KEY DEFAULT 1, price DECIMAL(6,2) NOT NULL DEFAULT 3.25, memo CHAR(4) DEFAULT 'hi', tag VARCHAR(10) DEFAULT NULL)")!
	sql.close()
	sql = open(root, 'main', 'main')!
	defer {
		sql.close()
	}

	mut rows := sql.query('INSERT INTO stock DEFAULT VALUES RETURNING *')!
	first := rows.next() or { panic('missing default row') }
	assert first.get_int('ID')! == 1
	assert first.get_string('PRICE')! == '3.25'
	assert first.get_string('MEMO')! == 'hi  '
	assert first.get_null('TAG')!
	rows = sql.query('INSERT INTO stock (id,price,memo) VALUES (2,DEFAULT,NULL) RETURNING price,memo')!
	second := rows.next() or { panic('missing explicit default') }
	assert second.get_string('PRICE')! == '3.25'
	assert second.get_null('MEMO')!

	sql.query_script('CREATE TABLE source_ids (id BIGINT PRIMARY KEY); INSERT INTO source_ids VALUES (3),(4);')!
	rows = sql.query('INSERT INTO stock (id) SELECT id FROM source_ids ORDER BY id RETURNING price,memo')!
	for _ in 0 .. 2 {
		row := rows.next() or { panic('missing INSERT SELECT default') }
		assert row.get_string('PRICE')! == '3.25'
		assert row.get_string('MEMO')! == 'hi  '
	}
	rows = sql.query('UPDATE stock SET memo=DEFAULT,price=10 WHERE id=2 RETURNING memo')!
	assert (rows.next() or { panic('missing updated default') }).get_string('MEMO')! == 'hi  '
	rows = sql.query('INSERT INTO stock (id) VALUES (2) ON CONFLICT (id) DO UPDATE SET price=DEFAULT RETURNING price')!
	assert (rows.next() or { panic('missing upsert default') }).get_string('PRICE')! == '3.25'
	rows = sql.query('MERGE INTO stock t USING (VALUES (2),(5)) AS s(id) ON t.id=s.id WHEN MATCHED THEN UPDATE SET price=DEFAULT WHEN NOT MATCHED THEN INSERT (id,price) VALUES (s.id,DEFAULT) RETURNING t.price,t.memo')!
	for _ in 0 .. 2 {
		row := rows.next() or { panic('missing MERGE default') }
		assert row.get_string('PRICE')! == '3.25'
		assert row.get_string('MEMO')! == 'hi  '
	}
	assert rows.next() == none
}

fn test_add_column_defaults_freeze_historical_rows_and_native_writes_get_current_default() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-default-backfill-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script('CREATE TABLE stock (id BIGINT PRIMARY KEY); INSERT INTO stock VALUES (1);')!
	db = storage.open_database(root, 'main')!
	before := db.checkout('main')!
	db.create_branch('other', before.cid)!
	db.close()!
	sql.query_script("ALTER TABLE stock ADD COLUMN note VARCHAR(12) NOT NULL DEFAULT 'old'; ALTER TABLE stock ALTER COLUMN note SET DEFAULT 'new';")!
	sql.query('INSERT INTO stock (id) VALUES (2)')!
	mut other := open(root, 'main', 'other')!
	mut rows := other.query('SELECT note FROM stock')!
	assert (rows.next() or { panic('missing unmaterialized historical row') }).get_string('NOTE')! == 'old'
	other.close()

	db = storage.open_database(root, 'main')!
	mut write := storage.TypedWriteSet.new()
	mut native := storage.TypedRowData.new()
	native.set('ID', i64(3))
	write.put('STOCK', 'native-three'.bytes(), native)
	db.apply_typed_write_set('main', write, storage.ChunkConfig.default(), storage.CommitMeta{})!
	session := db.open_session('main')!
	assert session.get_row(mut db, 'STOCK', 'native-three'.bytes())!.data.get('NOTE')! == storage.ColumnValue('new')
	mut historical := db.snapshot_table_reader_for_commit(before.cid, 'STOCK')!
	assert historical.get_row('1'.bytes())!.data.get('NOTE')! == storage.ColumnValue('old')
	db.close()!
	sql.query_script("BEGIN; ALTER TABLE stock ALTER note SET DEFAULT 'change'; ROLLBACK; ALTER TABLE stock RENAME COLUMN note TO text_value;")!
	rows = sql.query('INSERT INTO stock (id) VALUES (4) RETURNING text_value')!
	assert (rows.next() or { panic('missing renamed default') }).get_string('TEXT_VALUE')! == 'new'
	sql.query('ALTER TABLE stock ALTER text_value DROP DEFAULT')!
	mut rejected := false
	sql.query('INSERT INTO stock VALUES (5,DEFAULT)') or {
		assert err.code() == vsql.sqlstate_to_int('23502'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	sql.query_script("ALTER TABLE stock DROP COLUMN text_value; ALTER TABLE stock ADD COLUMN text_value VARCHAR(12) DEFAULT 'readded';")!
	rows = sql.query('SELECT text_value FROM stock WHERE id=1')!
	assert (rows.next() or { panic('missing fresh slot') }).get_string('TEXT_VALUE')! == 'readded'
}

fn test_sql_clock_defaults_use_the_statement_clock_and_freeze_add_column() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-clock-defaults-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.sql_clock = fn () (time.Time, i16) {
		return time.new(
			year:       2026
			month:      12
			day:        8
			hour:       1
			minute:     2
			second:     3
			nanosecond: 123456000
		), i16(480)
	}
	sql.query_script('CREATE TABLE events (id BIGINT PRIMARY KEY); INSERT INTO events VALUES (1); ALTER TABLE events ADD stamped TIMESTAMP(6) WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP(3);')!
	sql.sql_clock = fn () (time.Time, i16) {
		return time.new(
			year:       2026
			month:      12
			day:        9
			hour:       1
			minute:     2
			second:     3
			nanosecond: 987654000
		), i16(480)
	}
	sql.query_script('INSERT INTO events (id) VALUES (2); ALTER TABLE events ADD today DATE DEFAULT CURRENT_DATE;')!
	mut rows := sql.query('SELECT stamped,today FROM events ORDER BY id')!
	first := rows.next() or { panic('missing backfilled timestamp') }
	second := rows.next() or { panic('missing dynamic timestamp') }
	assert first.get_string('STAMPED')! == '2026-12-08T01:02:03.123000+0800'
	assert second.get_string('STAMPED')! == '2026-12-09T01:02:03.987000+0800'
	assert first.get_string('TODAY')! == '2026-12-09'
}
