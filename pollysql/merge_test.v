module pollysql

import os
import storage
import time
import vsql

fn test_merge_applies_insert_update_delete_and_missing_source_in_one_transaction() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-merge-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script("CREATE TABLE stock (id BIGINT, qty BIGINT, PRIMARY KEY(id)); INSERT INTO stock VALUES (1,10),(2,20),(4,40),(5,50); CREATE TABLE incoming (id BIGINT, qty BIGINT, directive VARCHAR(10), PRIMARY KEY(id)); INSERT INTO incoming VALUES (1,5,'add'),(2,0,'remove'),(3,30,'add'),(4,0,'leave');")!
	sql.query('BEGIN')!
	mut rows := sql.query("MERGE INTO stock AS t USING incoming AS s ON t.id=s.id WHEN MATCHED AND s.directive='remove' THEN DELETE WHEN MATCHED AND s.directive='add' THEN UPDATE SET qty=t.qty+s.qty WHEN MATCHED THEN DO NOTHING WHEN NOT MATCHED BY TARGET AND s.directive='add' THEN INSERT (id,qty) VALUES (s.id,s.qty) WHEN NOT MATCHED BY SOURCE AND t.qty >= 50 THEN DELETE RETURNING t.*")!
	mut affected := map[int]int{}
	for row in rows {
		affected[row.get_int('ID')!] = row.get_int('QTY')!
	}
	assert affected == {
		1: 15
		2: 20
		3: 30
		5: 50
	}
	rows = sql.query('SELECT id,qty FROM stock ORDER BY id')!
	for id in [1, 3, 4] {
		assert (rows.next() or { panic('missing merged row') }).get_int('ID')! == id
	}
	assert rows.next() == none
	sql.query('ROLLBACK')!
	rows = sql.query('SELECT id FROM stock ORDER BY id')!
	for id in [1, 2, 4, 5] {
		assert (rows.next() or { panic('missing rolled back row') }).get_int('ID')! == id
	}
	assert rows.next() == none
}

fn test_merge_is_atomic_on_cardinality_and_constraint_errors() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-merge-conflicts-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script('CREATE TABLE stock (id BIGINT, qty BIGINT NOT NULL, PRIMARY KEY(id)); INSERT INTO stock VALUES (1,10);')!
	mut rejected := false
	sql.query('MERGE INTO stock t USING (VALUES (2,20),(1,1),(1,2)) s(id,qty) ON t.id=s.id WHEN MATCHED THEN UPDATE SET qty=t.qty+s.qty WHEN NOT MATCHED THEN INSERT VALUES (s.id,s.qty)') or {
		assert err.code() == vsql.sqlstate_to_int('21000'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	mut rows := sql.query('SELECT id,qty FROM stock')!
	row := rows.next() or { panic('missing original row') }
	assert row.get_int('ID')! == 1
	assert row.get_int('QTY')! == 10
	assert rows.next() == none

	rejected = false
	sql.query('MERGE INTO stock t USING (VALUES (1,99),(2,20),(2,21)) s(id,qty) ON t.id=s.id WHEN MATCHED THEN UPDATE SET qty=s.qty WHEN NOT MATCHED THEN INSERT VALUES (s.id,s.qty)') or {
		assert err.code() == vsql.sqlstate_to_int('23505'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	rows = sql.query('SELECT id,qty FROM stock')!
	assert (rows.next() or { panic('missing original row') }).get_int('QTY')! == 10
	assert rows.next() == none
}

fn test_merge_uses_projected_source_positions_and_view_snapshots() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-merge-source-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script('CREATE TABLE stock (id BIGINT, qty BIGINT, PRIMARY KEY(id)); INSERT INTO stock VALUES (1,1); CREATE TABLE feed (id BIGINT, qty BIGINT, PRIMARY KEY(id)); INSERT INTO feed VALUES (1,10),(2,20); CREATE VIEW payload AS SELECT id,qty FROM feed;')!
	mut command := sql.prepare('MERGE INTO stock AS t USING (SELECT id AS repeated,qty AS repeated FROM payload WHERE qty>:minimum) AS s (new_id,new_qty) ON t.id=s.new_id WHEN MATCHED THEN UPDATE SET qty=s.new_qty WHEN NOT MATCHED THEN INSERT VALUES (s.new_id,s.new_qty)')!
	mut result := command.query({
		'minimum': vsql.new_integer_value(5)
	})!
	assert (result.next() or { panic('missing merge count') }).get_string('msg')! == 'MERGE 2'
	mut rows := sql.query('SELECT id,qty FROM stock ORDER BY id')!
	for id in 1 .. 3 {
		row := rows.next() or { panic('missing merged row') }
		assert row.get_int('ID')! == id
		assert row.get_int('QTY')! == id * 10
	}
	assert rows.next() == none
}
