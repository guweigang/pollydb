module pollysql

import os
import storage
import time
import vsql

fn test_catalog_readers_keep_their_published_revision_across_ddl() ! {
	root := os.join_path(os.temp_dir(), 'polly-catalog-revision-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut writer := create_database(root, CreateOptions{ engine: .pollytree })!
	defer { writer.close() }
	writer.query_script('CREATE TABLE items (id BIGINT PRIMARY KEY); INSERT INTO items VALUES (1);')!
	mut old := open(root, 'main', 'main')!
	defer { old.close() }
	mut fresh := open(root, 'main', 'main')!
	defer { fresh.close() }
	assert old.pg_begin_catalog_snapshot()!
	writer.query_script('ALTER TABLE items ADD COLUMN qty BIGINT; UPDATE items SET qty = 42 WHERE id = 1;')!
	assert fresh.pg_begin_catalog_snapshot()!
	mut current := fresh.query('SELECT * FROM items')!
	assert current.columns.len == 2
	assert (current.next() or { return error('missing row in new publication') }).get_int('QTY')! == 42
	fresh.pg_end_catalog_snapshot()
	mut pinned := old.query('SELECT * FROM items')!
	assert pinned.columns.len == 1
	assert (pinned.next() or { return error('missing row in pinned publication') }).get_int('ID')! == 1
	old.pg_end_catalog_snapshot()
	assert old.pg_begin_catalog_snapshot()!
	assert old.query('SELECT * FROM items')!.columns.len == 2
	old.pg_end_catalog_snapshot()
}

fn test_memory_engine_shares_sql_behavior_and_rolls_back() ! {
	mut database := storage.MemoryDatabase.new('main')!
	mut writer := open_memory(mut database, 'main')!
	defer {
		writer.close()
	}
	mut reader := open_memory(mut database, 'main')!
	defer {
		reader.close()
	}
	writer.query_script("
		BEGIN;
		CREATE SCHEMA inventory;
		SET SCHEMA 'INVENTORY';
		CREATE SEQUENCE ids START WITH 10;
		CREATE TABLE parent (id BIGINT PRIMARY KEY, amount BIGINT DEFAULT 2 CHECK (amount>=0));
		CREATE TABLE child (id BIGINT PRIMARY KEY, parent_id BIGINT REFERENCES parent ON DELETE CASCADE ON UPDATE CASCADE);
		CREATE INDEX child_parent ON child(parent_id);
		INSERT INTO parent (id) VALUES(NEXT VALUE FOR ids);
		INSERT INTO child VALUES(1,10);
		CREATE VIEW totals AS SELECT id,amount FROM parent;
		COMMIT;
	")!
	mut rows := reader.query('SELECT id,amount FROM inventory.totals')!
	first := rows.next() or { panic('missing committed row in another memory connection') }
	assert first.get_int('ID')! == 10
	assert first.get_int('AMOUNT')! == 2

	database.create_branch('snapshot', 'main')!
	writer.query_script('BEGIN; UPDATE parent SET id=20 WHERE id=10;')!
	rows = reader.query('SELECT parent_id FROM inventory.child')!
	assert (rows.next() or { panic('missing isolated row') }).get_int('PARENT_ID')! == 10
	rows = writer.query('SELECT parent_id FROM child WHERE parent_id=20')!
	assert (rows.next() or { panic('missing staged cascade') }).get_int('PARENT_ID')! == 20
	writer.query('ROLLBACK')!
	writer.query_script('
		MERGE INTO parent t USING (VALUES (10,3),(11,4)) AS s(id,n) ON t.id=s.id
		  WHEN MATCHED THEN UPDATE SET amount=s.n
		  WHEN NOT MATCHED THEN INSERT (id,amount) VALUES(s.id,s.n);
	')!
	mut historical := open_memory(mut database, 'snapshot')!
	defer {
		historical.close()
	}
	rows = historical.query('SELECT amount FROM inventory.totals')!
	assert (rows.next() or { panic('missing snapshot row') }).get_int('AMOUNT')! == 2
	writer.query_script('DROP VIEW totals; ALTER TABLE parent DROP CONSTRAINT amount_check; ALTER TABLE parent ALTER amount TYPE VARCHAR(10) USING amount+1;')!
	rows = historical.query('SELECT amount FROM inventory.parent')!
	assert (rows.next() or { panic('missing retyped historical row') }).get_string('AMOUNT')! == '3'
}

fn test_memory_engine_sequences_and_serializable_commits() ! {
	mut database := storage.MemoryDatabase.new('main')!
	mut first := open_memory(mut database, 'main')!
	defer {
		first.close()
	}
	mut second := open_memory(mut database, 'main')!
	defer {
		second.close()
	}
	first.query_script('CREATE SEQUENCE ids; CREATE TABLE work (id BIGINT PRIMARY KEY);')!
	first.query_script('BEGIN; INSERT INTO work VALUES (NEXT VALUE FOR ids);')!
	second.query('INSERT INTO work VALUES (NEXT VALUE FOR ids)')!
	mut rejected := false
	first.query('COMMIT') or {
		assert err.code() == vsql.sqlstate_to_int('40001'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	first.query('ROLLBACK')!
	mut rows := first.query('SELECT id FROM work')!
	assert (rows.next() or { panic('missing winning row') }).get_int('ID')! == 2
	first.query_script('ALTER SEQUENCE ids RESTART WITH 20; INSERT INTO work VALUES(NEXT VALUE FOR ids);')!
	rows = second.query('SELECT id FROM work WHERE id=20')!
	assert (rows.next() or { panic('missing restarted sequence value') }).get_int('ID')! == 20
}

fn test_create_database_selects_a_storage_engine() ! {
	root := os.join_path(os.temp_dir(), 'polly-sql-engines-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut in_memory := create_database(root, CreateOptions{ engine: .memory })!
	in_memory.query_script('CREATE TABLE transient (id BIGINT PRIMARY KEY); INSERT INTO transient VALUES(1);')!
	in_memory.close()
	assert !os.exists(root)

	mut on_disk := create_database(root, CreateOptions{ engine: .pollytree })!
	on_disk.query_script('CREATE TABLE durable (id BIGINT PRIMARY KEY); INSERT INTO durable VALUES(1);')!
	on_disk.close()
	on_disk = open(root, 'main', 'main')!
	defer {
		on_disk.close()
	}
	mut rows := on_disk.query('SELECT id FROM durable')!
	assert (rows.next() or { panic('missing persisted row') }).get_int('ID')! == 1

	path := os.join_path(root, 'standalone.pollydb')
	mut single_file := create_database(path, CreateOptions{ engine: .file })!
	single_file.query_script('CREATE TABLE durable (id BIGINT PRIMARY KEY); INSERT INTO durable VALUES(2);')!
	single_file.close()
	single_file = open_file_database(path)!
	defer {
		single_file.close()
	}
	single_file.query_script('BEGIN; UPDATE durable SET id=9 WHERE id=2; ROLLBACK;')!
	single_file.query_script('BEGIN; DELETE FROM durable WHERE id=2;')!
	single_file.close()
	single_file = open_file_database(path)!
	rows = single_file.query('SELECT id FROM durable')!
	assert (rows.next() or { panic('missing file database row') }).get_int('ID')! == 2
}

fn test_file_engine_rejects_stale_commits_and_persists_catalog_and_sequences() ! {
	root := os.join_path(os.temp_dir(), 'polly-file-sql-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir(root)!
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'inventory.pollydb')
	mut first := create_database(path, CreateOptions{ engine: .file })!
	defer {
		first.close()
	}
	mut second := open_file_database(path)!
	first.query_script('CREATE SCHEMA inventory;
		CREATE SEQUENCE inventory.ids START WITH 10;
		CREATE TABLE inventory.entry (id BIGINT PRIMARY KEY, amount BIGINT CHECK (amount >= 0));
		CREATE VIEW inventory.totals AS SELECT id, amount FROM inventory.entry;')!
	first.query_script('BEGIN; INSERT INTO inventory.entry VALUES (NEXT VALUE FOR inventory.ids, 11);')!
	mut invisible := second.query('SELECT id FROM inventory.entry')!
	assert invisible.next() == none
	second.query('INSERT INTO inventory.entry VALUES (NEXT VALUE FOR inventory.ids, 22)')!
	mut rejected := false
	first.query('COMMIT') or {
		assert err.code() == vsql.sqlstate_to_int('40001'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	first.query('ROLLBACK')!
	second.close()

	mut reopened := open_file_database(path)!
	defer {
		reopened.close()
	}
	mut rows := reopened.query('SELECT id, amount FROM inventory.totals')!
	row := rows.next() or { panic('missing committed row') }
	assert row.get_int('ID')! == 11
	assert row.get_int('AMOUNT')! == 22
	assert rows.next() == none
	rows = reopened.query('INSERT INTO inventory.entry VALUES (NEXT VALUE FOR inventory.ids, 33) RETURNING id')!
	assert (rows.next() or { panic('missing sequence value') }).get_int('ID')! == 12
	assert os.ls(root)! == ['inventory.pollydb']
}

fn test_file_engine_rejects_an_unrecognized_file_without_modifying_it() ! {
	root := os.join_path(os.temp_dir(), 'polly-file-format-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir(root)!
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'invalid.pollydb')
	payload := 'unrecognized database format'
	os.write_file(path, payload)!
	open_file_database(path) or {
		assert err.msg().contains('expected a PollyDB .pollydb file')
		assert os.read_file(path)! == payload
		return
	}
	panic('opened an unrecognized file as a PollyDB database')
}
