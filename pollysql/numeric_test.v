module pollysql

import os
import storage
import time
import vsql

fn test_sql_float_columns_round_trip_with_native_writes_and_indexes() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-float-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query('CREATE TABLE measurements (id BIGINT, reading REAL, calibrated DOUBLE PRECISION, PRIMARY KEY (id))')!
	sql.query('INSERT INTO measurements VALUES (1, 0.1, -0.25), (2, NULL, 0.3)')!
	sql.query('UPDATE measurements SET calibrated = 0.300000000000001 WHERE id = 2')!

	db = storage.open_database(root, 'main')!
	defer {
		db.close_without_checkpoint()
	}
	spec := db.table_spec('MEASUREMENTS')!
	assert spec.table.column('READING')!.typ == .f32_
	assert spec.table.column('CALIBRATED')!.typ == .f64_
	db.register_or_update_table(storage.TypedTableSpec.new(spec.table, [
		storage.SchemaIndexDef.new('calibrated', 'CALIBRATED')!,
	])!)!
	session := db.open_session('main')!
	cfg := storage.ChunkConfig.default()
	db.rebuild_indexes_at_branch('main', ['MEASUREMENTS'], cfg)!
	mut native := storage.TypedRowData.new()
	native.set('ID', i64(3))
	native.set('READING', f64(0.2))
	native.set('CALIBRATED', f64(-2.5))
	session.put_row(mut db, 'MEASUREMENTS', 'native'.bytes(), native, cfg,
		storage.CommitMeta{ message: 'native float row' })!
	ordered := session.lookup_index_ordered(mut db, 'MEASUREMENTS', 'calibrated',
		storage.NullValue{}, false, []u8{}, 0, false)!
	assert ordered.len == 3
	assert ordered.map(it.data.get('ID') or { storage.NullValue{} }) == [
		storage.ColumnValue(i64(3)),
		storage.ColumnValue(i64(1)),
		storage.ColumnValue(i64(2)),
	]

	mut rows := sql.query('SELECT id, reading, calibrated FROM measurements ORDER BY calibrated')!
	first := rows.next() or { panic('missing native float row') }
	assert first.get_int('ID')! == 3
	assert first.get_f64('READING')! == f64(f32(0.2))
	assert first.get_f64('CALIBRATED')! == -2.5
	second := rows.next() or { panic('missing SQL float row') }
	assert second.get_f64('READING')! == f64(f32(0.1))
	third := rows.next() or { panic('missing changed SQL float row') }
	assert third.get_f64('CALIBRATED')! == 0.300000000000001

	mut invalid := false
	sql.query('INSERT INTO measurements VALUES (4, 1e100, 1.0)') or {
		assert err.code() == vsql.sqlstate_to_int('22003'), err.msg()
		invalid = true
	}
	assert invalid
	rows = sql.query('SELECT id FROM measurements WHERE id = 4')!
	assert rows.next() == none
}
