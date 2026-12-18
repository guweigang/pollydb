module pollysql

import os
import storage
import time
import vsql

fn test_sql_upsert_uses_logical_primary_key_and_returns_written_rows() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-upsert-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('stock', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('qty', .i64_, false)!,
	], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [])!)!
	native := db.open_session('main')!
	mut initial := storage.TypedRowData.new()
	initial.set('id', i64(2))
	initial.set('qty', i64(20))
	mut initial_write := storage.TypedWriteSet.new()
	initial_write.put('stock', '1'.bytes(), initial)
	native.apply_write_set(mut db, initial_write, storage.ChunkConfig.default(), storage.CommitMeta{})!
	db.close()!

	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query('BEGIN')!
	mut rows := sql.query('INSERT INTO stock VALUES (1, 10), (2, 99), (1, 88) ON CONFLICT DO NOTHING RETURNING id, qty')!
	inserted := rows.next() or { panic('missing new row') }
	assert inserted.get_int('ID')! == 1
	assert inserted.get_int('QTY')! == 10
	assert rows.next() == none
	mut upsert := sql.prepare('INSERT INTO stock VALUES (2, :delta), (2, 5), (3, 9) ON CONFLICT (id) DO UPDATE SET qty = stock.qty + excluded.qty WHERE excluded.qty > 0 RETURNING id, qty')!
	rows = upsert.query({
		'delta': vsql.new_integer_value(-1)
	})!
	updated := rows.next() or { panic('missing updated native row') }
	assert updated.get_int('ID')! == 2
	assert updated.get_int('QTY')! == 25
	assert (rows.next() or { panic('missing additional insert') }).get_int('ID')! == 3
	assert rows.next() == none
	sql.query('COMMIT')!
	db = storage.open_database(root, 'main')!
	native_after := db.open_session('main')!
	stored := native_after.get_row(mut db, 'stock', '1'.bytes())!
	assert stored.data.get('id')! == storage.ColumnValue(i64(2))
	assert stored.data.get('qty')! == storage.ColumnValue(i64(25))
	assert native_after.scan_table(mut db, 'stock', 0)!.len == 3
	db.close()!
}

fn test_sql_upsert_composite_select_and_cardinality_error() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-upsert-composite-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script("CREATE TABLE stock (site CHAR(3), id BIGINT, qty BIGINT, PRIMARY KEY (site,id)); INSERT INTO stock VALUES ('a',1,10); CREATE TABLE incoming (id BIGINT, qty BIGINT, PRIMARY KEY(id)); INSERT INTO incoming VALUES (1,2), (2,4);")!
	sql.query('BEGIN')!
	mut rows := sql.query("INSERT INTO stock SELECT 'a',id,qty FROM incoming ORDER BY id ON CONFLICT (id,site) DO UPDATE SET qty=qty+excluded.qty RETURNING id,qty")!
	assert (rows.next() or { panic('missing conflict update') }).get_int('QTY')! == 12
	assert (rows.next() or { panic('missing insert from SELECT') }).get_int('QTY')! == 4
	assert rows.next() == none
	sql.query('ROLLBACK')!
	rows = sql.query('SELECT COUNT(*) AS n FROM stock')!
	assert (rows.next() or { panic('missing rolled back count') }).get_int('N')! == 1

	mut rejected := false
	sql.query("INSERT INTO stock VALUES ('b',1,1), ('b',1,2) ON CONFLICT (site,id) DO UPDATE SET qty=excluded.qty") or {
		assert err.code() == vsql.sqlstate_to_int('21000'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	rows = sql.query('SELECT COUNT(*) AS n FROM stock')!
	assert (rows.next() or { panic('missing count after rejected statement') }).get_int('N')! == 1
	rejected = false
	sql.query("INSERT INTO stock VALUES ('c',1,1) ON CONFLICT (qty) DO NOTHING") or {
		assert err.code() == vsql.sqlstate_to_int('42P10'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
}

fn test_upsert_can_move_a_key_and_insert_a_new_row_at_the_old_key() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-upsert-move-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query_script('CREATE TABLE stock (id BIGINT, qty BIGINT, PRIMARY KEY (id)); INSERT INTO stock VALUES (1,10);')!
	mut rows := sql.query('INSERT INTO stock VALUES (1,20), (1,30) ON CONFLICT (id) DO UPDATE SET id=2, qty=excluded.qty RETURNING id, qty')!
	moved := rows.next() or { panic('missing moved row') }
	assert moved.get_int('ID')! == 2
	assert moved.get_int('QTY')! == 20
	inserted := rows.next() or { panic('missing new row at the vacated key') }
	assert inserted.get_int('ID')! == 1
	assert inserted.get_int('QTY')! == 30
	assert rows.next() == none
}

fn test_primary_lookup_tracks_roots_savepoints_and_native_collisions() ! {
	root := os.join_path(os.temp_dir(), 'primary-lookup-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut backend := open_repository_backend(root, 'main', 'main', '', false)!
	mut sql := open_sql_backend(mut backend)!
	defer { sql.close() }
	sql.query_script('CREATE TABLE items (id BIGINT PRIMARY KEY, qty BIGINT); BEGIN; INSERT INTO items VALUES (1,10),(2,20);')!
	spec := backend.tx.table_spec('ITEMS')!
	first := backend.tx.transaction().current_tree().root.cid
	assert backend.primary_proof.matches(first, spec.table)
	assert !backend.primary_proof.matches(first, storage.TableDef{ ...spec.table, primary_key: ['QTY'] })
	backend.create_savepoint()
	sql.query('INSERT INTO items VALUES (3,30)')!
	second := backend.tx.transaction().current_tree().root.cid
	assert first != second && backend.primary_proof.matches(second, spec.table)
	backend.restore_savepoint(0)
	backend.discard_savepoints(0)
	assert !backend.primary_proof.matches(backend.tx.transaction().current_tree().root.cid, spec.table)
	sql.query('INSERT INTO items VALUES (3,31)')!
	// Reuse the physical address for 4 to store a different logical key.
	mut native := storage.TypedRowData.new()
	native.set('ID', i64(40))
	native.set('QTY', i64(41))
	backend.tx.put_rows(spec.name(), {'4': native}, storage.ChunkConfig.default())!
	assert !backend.primary_proof.matches(backend.tx.transaction().current_tree().root.cid, spec.table)
	mut rows := sql.query('INSERT INTO items VALUES (40,42),(4,44) ON CONFLICT (id) DO NOTHING RETURNING id')!
	assert (rows.next() or { panic('missing displaced row') }).get_int('ID')! == 4
	assert rows.next() == none
	assert backend.tx.get_row(spec.name(), '4'.bytes())!.data.get('ID')! == storage.ColumnValue(i64(40))
	assert !backend.primary_proof.matches(backend.tx.transaction().current_tree().root.cid, spec.table)
	assert backend.tx.count_rows(spec.name())! == 5
	sql.query('ROLLBACK')!
}

fn test_primary_probes_detect_duplicate_batches_and_moved_conflicts() ! {
	root := os.join_path(os.temp_dir(), 'primary-duplicates-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut sql := create_database(root, CreateOptions{})!
	defer { sql.close() }
	sql.query_script('CREATE TABLE pairs (a BIGINT, b BIGINT, qty BIGINT, PRIMARY KEY(a,b)); INSERT INTO pairs VALUES (1,1,10),(1,2,20);')!
	for statement in [
		'INSERT INTO pairs VALUES (1,3,30),(1,3,31)',
		'INSERT INTO pairs VALUES (1,3,30),(1,2,21)',
		'INSERT INTO pairs VALUES (1,1,11) ON CONFLICT (a,b) DO UPDATE SET b=2',
	] {
		mut duplicate := false
		sql.query(statement) or {
			assert err.code() == vsql.sqlstate_to_int('23505'), err.msg()
			duplicate = true
		}
		assert duplicate
	}
	mut rows := sql.query('SELECT qty FROM pairs ORDER BY b')!
	mut values := []int{}
	for row in rows { values << row.get_int('QTY')! }
	assert values == [10,20]
}
