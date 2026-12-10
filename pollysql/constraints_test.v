module pollysql

import os
import storage
import time
import vsql

fn test_sql_foreign_and_unique_constraints_survive_reopen_and_rollback() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-constraints-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	sql.query_script("BEGIN; CREATE TABLE parent (id BIGINT PRIMARY KEY, region VARCHAR(5) NOT NULL, code VARCHAR(5) UNIQUE, CONSTRAINT regional_key UNIQUE(region,code)); CREATE TABLE child (id BIGINT PRIMARY KEY, parent_id BIGINT REFERENCES parent ON DELETE NO ACTION, region VARCHAR(5), parent_code VARCHAR(5), CONSTRAINT child_company FOREIGN KEY (region,parent_code) REFERENCES parent(region,code) ON UPDATE RESTRICT); INSERT INTO parent VALUES (1,'east','one'),(2,'west',NULL),(3,'west',NULL); INSERT INTO child VALUES (10,1,'east','one'),(11,NULL,'none',NULL); COMMIT;")!
	sql.close()
	sql = open(root, 'main', 'main')!
	defer {
		sql.close()
	}

	for statement, state in {
		"INSERT INTO parent VALUES (4,'north','one')":    '23505'
		"INSERT INTO child VALUES (12,999,'east','one')": '23503'
		"INSERT INTO child VALUES (12,1,'west','one')":   '23503'
		"UPDATE parent SET code='new' WHERE id=1":        '23503'
		'DELETE FROM parent WHERE id=1':                  '23503'
		'DROP TABLE parent':                              '2BP01'
	} {
		mut rejected := false
		sql.query(statement) or {
			assert err.code() == vsql.sqlstate_to_int(state), err.msg()
			rejected = true
			vsql.Result{}
		}
		assert rejected, statement
	}
	sql.query_script('BEGIN; DROP TABLE child; DROP TABLE parent; ROLLBACK;')!
	mut result := sql.query('SELECT COUNT(*) AS n FROM child')!
	assert (result.next() or { panic('missing restored rows') }).get_int('N')! == 2

	db = storage.open_database(root, 'main')!
	session := db.open_session('main')!
	assert session.sql_constraints('PARENT').len == 2
	assert session.sql_constraints('CHILD').map(it.referenced_table) == ['PARENT', 'PARENT']
	db.close()!
}

fn test_constraints_protect_native_mixed_and_split_branch_publication() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-native-constraints-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	sql.query_script('CREATE TABLE parent (id BIGINT PRIMARY KEY); INSERT INTO parent VALUES (1),(2); CREATE TABLE child (id BIGINT PRIMARY KEY, parent_id BIGINT REFERENCES parent); INSERT INTO child VALUES (1,1);')!
	sql.close()

	db = storage.open_database(root, 'main')!
	defer {
		db.close() or {}
	}
	cfg := storage.ChunkConfig.default()
	split := storage.ChunkConfig{ ...cfg, enable_split_backed_working_set: true }
	for options in [cfg, split] {
		before := db.checkout('main')!.cid
		mut remove := storage.TypedWriteSet.new()
		remove.delete('PARENT', '1'.bytes())
		mut rejected := false
		db.apply_typed_write_set('main', remove, options, storage.CommitMeta{}) or {
			assert err.code() == vsql.sqlstate_to_int('23503'), err.msg()
			rejected = true
			storage.BranchTypedTransactionResult{}
		}
		assert rejected
		assert db.checkout('main')!.cid == before
	}

	mut valid := storage.TypedWriteSet.new()
	mut row := storage.TypedRowData.new()
	row.set('ID', i64(2))
	row.set('PARENT_ID', i64(2))
	valid.put('CHILD', 'opaque-2'.bytes(), row)
	db.apply_typed_write_set('main', valid, split, storage.CommitMeta{})!
	session := db.open_session('main')!
	assert session.get_row(mut db, 'CHILD', 'opaque-2'.bytes())!.data.get('PARENT_ID')! == storage.ColumnValue(i64(2))
}

fn test_sql_constraints_validate_before_catalog_commit() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-constraint-validation-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query('CREATE TABLE parent (id BIGINT PRIMARY KEY, other BIGINT)')!
	for statement, state in {
		'CREATE TABLE bad (id BIGINT PRIMARY KEY, parent_id BIGINT REFERENCES parent(other))': '42830'
		'CREATE TABLE bad (id BIGINT PRIMARY KEY, parent_id VARCHAR(10) REFERENCES parent)':   '42804'
	} {
		mut rejected := false
		sql.query(statement) or {
			assert err.code() == vsql.sqlstate_to_int(state), err.msg()
			rejected = true
			vsql.Result{}
		}
		assert rejected
	}
	sql.query_script('CREATE SCHEMA upstream; CREATE TABLE upstream.folder (id BIGINT PRIMARY KEY); INSERT INTO upstream.folder VALUES (1); CREATE TABLE child (id BIGINT PRIMARY KEY, folder BIGINT REFERENCES upstream.folder); INSERT INTO child VALUES (1,1); DROP SCHEMA upstream CASCADE; INSERT INTO child VALUES (2,999);')!
	mut result := sql.query('SELECT COUNT(*) AS n FROM child')!
	assert (result.next() or { panic('missing child rows') }).get_int('N')! == 2
}

fn test_unique_constraints_are_upsert_targets_and_compare_sql_values() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-unique-target-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script("CREATE TABLE stock (id BIGINT PRIMARY KEY, site VARCHAR(5), code VARCHAR(5), qty BIGINT, UNIQUE(site,code)); INSERT INTO stock VALUES (1,'east','part',10);")!
	mut result := sql.query("INSERT INTO stock VALUES (2,'east','part',5) ON CONFLICT (code,site) DO UPDATE SET qty=stock.qty+excluded.qty RETURNING id,qty")!
	row := result.next() or { panic('missing unique-conflict row') }
	assert row.get_int('ID')! == 1
	assert row.get_int('QTY')! == 15
	result = sql.query("INSERT INTO stock VALUES (2,'east','part',50),(3,'east',NULL,5),(4,'east',NULL,6) ON CONFLICT DO NOTHING RETURNING id")!
	for id in [3, 4] {
		assert (result.next() or { panic('missing null unique key insert') }).get_int('ID')! == id
	}
	assert result.next() == none

	sql.query_script("CREATE TABLE instants (id BIGINT PRIMARY KEY, observed TIMESTAMP(6) WITH TIME ZONE UNIQUE); INSERT INTO instants VALUES (1,TIMESTAMP '2024-03-01 00:15:00.000009+01:00'); CREATE TABLE markers (id BIGINT PRIMARY KEY, observed TIMESTAMP(3) WITH TIME ZONE REFERENCES instants(observed)); INSERT INTO instants VALUES (2,TIMESTAMP '2024-01-03 08:00:00.009000+01:00'); INSERT INTO markers VALUES (1,TIMESTAMP '2024-01-03 07:00:00.009+00:00');")!
	mut rejected := false
	sql.query("INSERT INTO instants VALUES (3,TIMESTAMP '2024-02-29 23:15:00.000009+00:00')") or {
		assert err.code() == vsql.sqlstate_to_int('23505'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
}

fn test_alter_constraint_checks_all_heads_and_handles_dependencies() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-alter-constraints-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut main := open(root, 'main', 'main')!
	defer {
		main.close()
	}
	main.query_script("CREATE TABLE parent (id BIGINT PRIMARY KEY, code VARCHAR(10)); INSERT INTO parent VALUES (1,'one'),(2,'two'); CREATE TABLE child (id BIGINT PRIMARY KEY, code VARCHAR(10)); INSERT INTO child VALUES (1,'one');")!
	db = storage.open_database(root, 'main')!
	branch_base := db.checkout('main')!
	db.create_branch('other', branch_base.cid)!
	db.close()!
	mut other := open(root, 'main', 'other')!
	defer {
		other.close()
	}
	other.query("UPDATE parent SET code='one' WHERE id=2")!
	mut rejected := false
	main.query('ALTER TABLE parent ADD CONSTRAINT parent_code UNIQUE (code)') or {
		assert err.code() == vsql.sqlstate_to_int('23505'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	other.query("UPDATE parent SET code='two' WHERE id=2")!
	main.query('ALTER TABLE parent ADD CONSTRAINT parent_code UNIQUE (code)')!
	main.query('ALTER TABLE child ADD CONSTRAINT child_code FOREIGN KEY (code) REFERENCES parent(code)')!
	rejected = false
	other.query("INSERT INTO child VALUES (2,'unknown')") or {
		assert err.code() == vsql.sqlstate_to_int('23503'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	rejected = false
	main.query('ALTER TABLE parent DROP CONSTRAINT parent_code RESTRICT') or {
		assert err.code() == vsql.sqlstate_to_int('2BP01'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	main.query_script('BEGIN; ALTER TABLE parent DROP CONSTRAINT parent_code CASCADE; ROLLBACK;')!
	rejected = false
	main.query("INSERT INTO child VALUES (2,'unknown')") or {
		assert err.code() == vsql.sqlstate_to_int('23503'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	main.query_script("ALTER TABLE parent DROP CONSTRAINT parent_code CASCADE; INSERT INTO child VALUES (2,'unknown'); INSERT INTO parent VALUES (3,'one');")!
}

fn test_sql_referential_actions_follow_changes_through_a_chain() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-fk-actions-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	sql.query_script("
		CREATE TABLE parent (id BIGINT PRIMARY KEY, code BIGINT UNIQUE);
		CREATE TABLE child (id BIGINT PRIMARY KEY REFERENCES parent ON UPDATE CASCADE ON DELETE CASCADE);
		CREATE TABLE leaf (id BIGINT PRIMARY KEY, child_id BIGINT REFERENCES child ON DELETE SET NULL ON UPDATE CASCADE);
		CREATE TABLE backup (id BIGINT PRIMARY KEY, code BIGINT DEFAULT 100 REFERENCES parent(code) ON DELETE SET DEFAULT);
		INSERT INTO parent VALUES (1,100),(2,200);
		INSERT INTO child VALUES (2);
		INSERT INTO leaf VALUES (10,2);
		INSERT INTO backup VALUES (1,200);
	")!
	sql.close()
	sql = open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script('BEGIN; UPDATE parent SET id=3 WHERE id=2;')!
	mut result := sql.query('SELECT child_id FROM leaf')!
	assert (result.next() or { panic('missing expected row') }).get_int('CHILD_ID')! == 3
	sql.query_script('ROLLBACK;')!
	result = sql.query('SELECT child_id FROM leaf')!
	assert (result.next() or { panic('missing expected row') }).get_int('CHILD_ID')! == 2
	sql.query_script('UPDATE parent SET id=3 WHERE id=2; DELETE FROM parent WHERE id=3;')!
	result = sql.query('SELECT child_id FROM leaf')!
	assert (result.next() or { panic('missing expected row') }).get('CHILD_ID')!.is_null
	result = sql.query('SELECT code FROM backup')!
	assert (result.next() or { panic('missing expected row') }).get_int('CODE')! == 100
	result = sql.query('SELECT id FROM child')!
	assert result.next() == none

	mut rejected := false
	sql.query('DELETE FROM parent WHERE id=1') or {
		assert err.code() == vsql.sqlstate_to_int('23503'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	result = sql.query('SELECT id FROM parent')!
	assert (result.next() or { panic('missing expected row') }).get_int('ID')! == 1
}

fn test_sql_referential_actions_cover_self_references_and_composite_keys() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-fk-actions-composite-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script("
		CREATE TABLE nodes (id BIGINT PRIMARY KEY, parent BIGINT REFERENCES nodes ON UPDATE CASCADE ON DELETE CASCADE);
		INSERT INTO nodes VALUES (1,1),(2,1),(3,2),(4,NULL);
		UPDATE nodes SET id=10 WHERE id=1;
		DELETE FROM nodes WHERE id=10;
		CREATE TABLE pairs (a BIGINT, b BIGINT, PRIMARY KEY (a,b));
		CREATE TABLE related (id BIGINT PRIMARY KEY, a BIGINT, b BIGINT NOT NULL,
			FOREIGN KEY (a,b) REFERENCES pairs ON UPDATE CASCADE ON DELETE SET NULL);
		INSERT INTO pairs VALUES (1,2),(3,4);
		INSERT INTO related VALUES (1,1,2),(2,3,4);
		UPDATE pairs SET a=a+10,b=b+10;
	")!
	mut result := sql.query('SELECT id FROM nodes')!
	assert (result.next() or { panic('missing expected row') }).get_int('ID')! == 4
	assert result.next() == none
	result = sql.query('SELECT a,b FROM related ORDER BY id')!
	first := (result.next() or { panic('missing expected row') })
	second := (result.next() or { panic('missing expected row') })
	assert first.get_int('A')! == 11
	assert first.get_int('B')! == 12
	assert second.get_int('A')! == 13
	assert second.get_int('B')! == 14

	mut rejected := false
	sql.query('DELETE FROM pairs WHERE a=11') or {
		assert err.code() == vsql.sqlstate_to_int('23502'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	result = sql.query('SELECT a FROM pairs WHERE a=11')!
	assert (result.next() or { panic('missing expected row') }).get_int('A')! == 11
}

fn test_sql_check_validates_existing_rows_and_survives_rename_and_reopen() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-check-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	sql.query_script("
		CREATE TABLE inventory (id BIGINT PRIMARY KEY, qty BIGINT CHECK (qty >= 0),
			limit_qty BIGINT, note VARCHAR(20),
			CONSTRAINT within_limit CHECK (inventory.qty <= limit_qty),
			CONSTRAINT restricted_note CHECK (note <> 'o''neil'));
		INSERT INTO inventory VALUES (1,NULL,0,NULL),(2,5,5,'ok');
		ALTER TABLE inventory ADD constraint qty_guard CHECK (qty < 10);
		ALTER TABLE inventory RENAME COLUMN qty TO remaining;
		ALTER TABLE inventory RENAME TO stock;
	")!
	sql.close()
	sql = open(root, 'main', 'main')!
	defer {
		sql.close()
	}

	for statement in [
		'UPDATE stock SET remaining=-1 WHERE id=2',
		'UPDATE stock SET remaining=6 WHERE id=2',
		"INSERT INTO stock VALUES (3,0,0,'o''neil')",
		'ALTER TABLE stock ADD CONSTRAINT missing CHECK (remaining < 5)',
		'MERGE INTO stock t USING (VALUES (2,12)) AS s(id,n) ON t.id=s.id WHEN MATCHED THEN UPDATE SET remaining=s.n',
	] {
		mut rejected := false
		sql.query(statement) or {
			assert err.code() == vsql.sqlstate_to_int('23514'), err.msg()
			rejected = true
			vsql.Result{}
		}
		assert rejected, statement
	}
	sql.query_script('BEGIN; ALTER TABLE stock DROP CONSTRAINT within_limit; UPDATE stock SET remaining=6 WHERE id=2; ROLLBACK;')!
	mut rows := sql.query('SELECT remaining FROM stock WHERE id=2')!
	assert (rows.next() or { panic('missing stock') }).get_int('REMAINING')! == 5
	sql.query_script('ALTER TABLE stock DROP COLUMN remaining CASCADE;')!
	sql.query('INSERT INTO stock VALUES (3,0,NULL)')!
}

fn test_sql_check_enforces_native_publication_and_binds_only_local_columns() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-native-check-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	sql.query_script("CREATE TABLE samples (id BIGINT PRIMARY KEY, n BIGINT CHECK (ABS(CAST(n AS DOUBLE PRECISION)) < 7)); INSERT INTO samples VALUES (1,0);")!
	for statement in [
		'ALTER TABLE samples ADD CHECK (unknown_field > 0)',
		'ALTER TABLE samples ADD CHECK (CURRENT_DATE > DATE \'2020-01-01\')',
		'ALTER TABLE samples ADD CHECK (COUNT(*) > 0)',
	] {
		mut rejected := false
		sql.query(statement) or {
			rejected = true
			vsql.Result{}
		}
		assert rejected, statement
	}
	sql.close()
	db = storage.open_database(root, 'main')!
	defer {
		db.close() or {}
	}
	mut row := storage.TypedRowData.new()
	row.set('ID', i64(2))
	row.set('N', i64(8))
	mut write := storage.TypedWriteSet.new()
	write.put('SAMPLES', '2'.bytes(), row)
	mut rejected := false
	db.apply_typed_write_set('main', write, storage.ChunkConfig.default(), storage.CommitMeta{}) or {
		assert err.code() == vsql.sqlstate_to_int('23514'), err.msg()
		rejected = true
		storage.BranchTypedTransactionResult{}
	}
	assert rejected
}
