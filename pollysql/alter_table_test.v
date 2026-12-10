module pollysql

import os
import storage
import time
import vsql

fn test_alter_layout_keeps_old_commits_readable_and_does_not_reuse_dropped_values() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-alter-layout-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut main := open(root, 'main', 'main')!
	defer {
		main.close()
	}
	main.query_script("CREATE TABLE entry (id BIGINT PRIMARY KEY, retired BIGINT NOT NULL, title VARCHAR(20)); INSERT INTO entry VALUES (1,77,'original');")!
	db = storage.open_database(root, 'main')!
	base := db.checkout('main')!
	db.create_branch('old', base.cid)!
	db.close()!
	mut old := open(root, 'main', 'old')!
	defer {
		old.close()
	}

	main.query_script("BEGIN; ALTER TABLE entry ADD COLUMN note VARCHAR(25); UPDATE entry SET note='staged' WHERE id=1; ALTER TABLE entry RENAME COLUMN title TO label; ALTER TABLE entry RENAME TO renamed; COMMIT;")!
	main.query_script('ALTER TABLE renamed DROP COLUMN retired; ALTER TABLE renamed ADD retired BIGINT;')!
	mut rows := main.query('SELECT label,note,retired FROM renamed WHERE id=1')!
	row := rows.next() or { panic('missing new-format row') }
	assert row.get_string('LABEL')! == 'original'
	assert row.get_string('NOTE')! == 'staged'
	assert row.get_null('RETIRED')!

	rows = old.query('SELECT label,note,retired FROM renamed WHERE id=1')!
	historical := rows.next() or { panic('missing historical row') }
	assert historical.get_string('LABEL')! == 'original'
	assert historical.get_null('NOTE')!
	assert historical.get_null('RETIRED')!

	main.query_script('BEGIN; ALTER TABLE renamed RENAME COLUMN label TO provisional; ALTER TABLE renamed ADD scratch BIGINT; ROLLBACK;')!
	rows = main.query('SELECT * FROM renamed')!
	assert rows.columns.map(it.name.sub_entity_name) == ['ID', 'LABEL', 'NOTE', 'RETIRED']
}

fn test_alter_preserves_native_physical_keys_and_projected_index_payloads() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-native-layout-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('entries', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('score', .i64_, false)!,
		storage.ColumnDef.new('note', .string_, true)!,
	], ['id'])!
	index := storage.SchemaIndexDef.covering_projected('by_score', 'score', ['id', 'note'])!
	db.register_table(storage.TypedTableSpec.new(table, [index])!)!
	native := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	mut stored := storage.TypedRowData.new()
	stored.set('id', i64(1))
	stored.set('score', i64(9))
	stored.set('note', 'native note')
	writes.put('entries', 'opaque-key'.bytes(), stored)
	native.apply_write_set(mut db, writes, storage.ChunkConfig.default(), storage.CommitMeta{})!
	db.close()!

	mut sql := open(root, 'main', 'main')!
	sql.query_script('ALTER TABLE entries RENAME COLUMN note TO "Label"; ALTER TABLE entries RENAME TO records; ALTER TABLE records ADD "memo" VARCHAR(10); ALTER TABLE records RENAME COLUMN id TO entry_id;')!
	sql.close()
	sql = open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	mut rows := sql.query('SELECT entry_id, "Label", "memo" FROM records WHERE score=9')!
	row := rows.next() or { panic('missing projected native row') }
	assert row.get_int('ENTRY_ID')! == 1
	assert row.get_string('Label')! == 'native note'
	assert row.get_null('memo')!

	db = storage.open_database(root, 'main')!
	read := db.open_session('main')!
	hits := read.lookup_index_projected(mut db, 'entries', 'by_score', i64(9), 0, [
		'ENTRY_ID',
		'Label',
	])!
	assert hits.len == 1
	assert hits[0].primary_key.bytestr() == 'opaque-key'
	assert hits[0].data.get('Label')! == storage.ColumnValue('native note')
	assert db.table_spec('entries')!.table.primary_key == ['ENTRY_ID']
	db.close()!
}

fn test_alter_not_null_scans_other_branches_and_preserves_view_heading() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-layout-heads-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut main := open(root, 'main', 'main')!
	defer {
		main.close()
	}
	main.query_script('CREATE TABLE stock (id BIGINT PRIMARY KEY); CREATE VIEW stable AS SELECT * FROM stock; INSERT INTO stock VALUES (1);')!
	db = storage.open_database(root, 'main')!
	base := db.checkout('main')!
	db.create_branch('other', base.cid)!
	db.close()!
	mut other := open(root, 'main', 'other')!
	defer {
		other.close()
	}
	main.query_script('ALTER TABLE stock ADD quantity BIGINT; UPDATE stock SET quantity=10;')!
	rows := main.query('SELECT * FROM stable')!
	assert rows.columns.len == 1
	mut failed := false
	main.query('ALTER TABLE stock ALTER COLUMN quantity SET NOT NULL') or {
		assert err.code() == vsql.sqlstate_to_int('23502'), err.msg()
		assert err.msg().contains('branch other')
		failed = true
		vsql.Result{}
	}
	assert failed
	other.query('UPDATE stock SET quantity=20')!
	main.query('ALTER TABLE stock ALTER COLUMN quantity SET NOT NULL')!
	db = storage.open_database(root, 'main')!
	mut historical := db.snapshot_table_reader_for_commit(base.cid, 'STOCK')!
	point := historical.get_row('1'.bytes())!
	assert point.data.get('QUANTITY')! is storage.NullValue
	db.close()!
	failed = false
	other.query('UPDATE stock SET quantity=NULL') or {
		assert err.code() == vsql.sqlstate_to_int('23502'), err.msg()
		failed = true
		vsql.Result{}
	}
	assert failed
	main.query('ALTER TABLE stock ALTER quantity DROP NOT NULL')!
	other.query('UPDATE stock SET quantity=NULL')!
}

fn test_alter_drop_column_handles_indexes_and_foreign_keys() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-layout-dependents-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script("CREATE TABLE parent (id BIGINT PRIMARY KEY, code VARCHAR(10) UNIQUE); CREATE INDEX parent_lookup ON parent(code); INSERT INTO parent VALUES (1,'matched'); CREATE TABLE child (id BIGINT PRIMARY KEY, parent_code VARCHAR(10) REFERENCES parent(code)); INSERT INTO child VALUES (1,'matched'); ALTER TABLE parent RENAME COLUMN code TO label;")!
	mut blocked := false
	sql.query('ALTER TABLE parent DROP COLUMN label RESTRICT') or {
		assert err.code() == vsql.sqlstate_to_int('2BP01')
		blocked = true
		vsql.Result{}
	}
	assert blocked
	blocked = false
	sql.query("INSERT INTO child VALUES(2,'missing')") or {
		assert err.code() == vsql.sqlstate_to_int('23503')
		blocked = true
		vsql.Result{}
	}
	assert blocked
	sql.query_script("ALTER TABLE parent DROP COLUMN label CASCADE; INSERT INTO child VALUES(2,'missing');")!
	db = storage.open_database(root, 'main')!
	session := db.open_session('main')!
	assert db.table_spec('PARENT')!.indexes.len == 0
	assert session.sql_constraints('CHILD').len == 0
	db.close()!
}

fn test_sql_alter_type_converts_historical_rows_and_freezes_using_inputs() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-alter-type-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	sql.query_script("
		CREATE TABLE amounts (id BIGINT PRIMARY KEY, n BIGINT DEFAULT 7, delta BIGINT, tag VARCHAR(10));
		INSERT INTO amounts VALUES (1,5,2,''),(2,NULL,3,NULL);
	")!
	sql.close()
	db = storage.open_database(root, 'main')!
	head := db.checkout('main')!
	db.create_branch('old', head.cid)!
	db.close()!
	sql = open(root, 'main', 'main')!
	sql.query_script("
		ALTER TABLE amounts ALTER COLUMN n TYPE VARCHAR(10) USING n+delta;
		ALTER TABLE amounts ALTER COLUMN delta SET DATA TYPE VARCHAR(10);
		ALTER TABLE amounts ALTER COLUMN tag TYPE VARCHAR(20);
		ALTER TABLE amounts RENAME COLUMN n TO total;
		UPDATE amounts SET delta='new' WHERE id=1;
		INSERT INTO amounts (id,delta) VALUES(3,'later');
	")!
	mut rows := sql.query('SELECT total,delta,tag FROM amounts ORDER BY id')!
	one := rows.next() or { panic('missing converted row') }
	two := rows.next() or { panic('missing null row') }
	three := rows.next() or { panic('missing defaulted row') }
	assert one.get_string('TOTAL')! == '7'
	assert one.get_string('DELTA')! == 'new'
	assert one.get_string('TAG')! == ''
	assert two.get('TOTAL')!.is_null
	assert two.get('TAG')!.is_null
	assert three.get_string('TOTAL')! == '7'
	sql.close()

	sql = open(root, 'main', 'old')!
	defer {
		sql.close()
	}
	rows = sql.query('SELECT total,delta FROM amounts WHERE id=1')!
	historical := rows.next() or { panic('missing historical branch') }
	assert historical.get_string('TOTAL')! == '7'
	assert historical.get_string('DELTA')! == '2'
	sql.query_script("ALTER TABLE amounts ALTER total TYPE BIGINT USING CAST(total AS BIGINT)+1; ALTER TABLE amounts ADD COLUMN extra BIGINT DEFAULT 5;")!
	rows = sql.query('SELECT total,extra FROM amounts WHERE id=1')!
	nested := rows.next() or { panic('missing chained conversion') }
	assert nested.get_int('TOTAL')! == 8
	assert nested.get_int('EXTRA')! == 5
}

fn test_sql_alter_type_rolls_back_on_overflow_on_any_open_branch() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-type-overflow-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	sql.query_script('CREATE TABLE amounts (id BIGINT PRIMARY KEY, units BIGINT); INSERT INTO amounts VALUES (1,50000);')!
	sql.close()
	db = storage.open_database(root, 'main')!
	head := db.checkout('main')!
	db.create_branch('overflow', head.cid)!
	db.close()!
	sql = open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query('UPDATE amounts SET units=123')!
	mut rejected := false
	sql.query('ALTER TABLE amounts ALTER units TYPE SMALLINT') or {
		assert err.code() == vsql.sqlstate_to_int('22003'), err.msg()
		assert err.msg().contains('branch overflow'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	sql.query('INSERT INTO amounts VALUES(2,70000)')!
	sql.query_script('BEGIN; ALTER TABLE amounts ALTER units TYPE VARCHAR(30); ROLLBACK;')!
	mut rows := sql.query('SELECT units FROM amounts WHERE id=2')!
	row := rows.next() or { panic('missing unchanged row') }
	assert row.get_int('UNITS')! == 70000
}
