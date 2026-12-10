module pollysql

import os
import math
import storage
import time
import vsql

fn test_sql_fixed_point_precision_and_scale_round_trip_through_native_storage() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-fixed-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query('CREATE TABLE ledger (id BIGINT, amount DECIMAL(38, 10), tax NUMERIC(3, 3), PRIMARY KEY (id))')!
	sql.query('INSERT INTO ledger VALUES (1, 1234567890123456789012345678.12345678909, 0.9999), (2, -0.00000000009, -0.0019)')!
	sql.query('UPDATE ledger SET amount = amount + 0.0000000001 WHERE id = 1')!
	sql.close()

	db = storage.open_database(root, 'main')!
	defer {
		db.close_without_checkpoint()
	}
	spec := db.table_spec('LEDGER')!
	assert spec.table.column('AMOUNT')!.sql_fixed_kind == .decimal
	assert spec.table.column('AMOUNT')!.sql_fixed_precision == 38
	assert spec.table.column('AMOUNT')!.sql_fixed_scale == 10
	assert spec.table.column('TAX')!.sql_fixed_kind == .numeric
	native := db.open_session('main')!
	rows := native.scan_table(mut db, 'LEDGER', 0)!
	assert rows[0].data.get('AMOUNT')! == storage.ColumnValue('1234567890123456789012345678.1234567891')
	assert rows[0].data.get('TAX')! == storage.ColumnValue('0.999')
	assert rows[1].data.get('AMOUNT')! == storage.ColumnValue('0.0000000000')
	assert rows[1].data.get('TAX')! == storage.ColumnValue('-0.001')

	mut row := storage.TypedRowData.new()
	row.set('ID', i64(3))
	row.set('AMOUNT', '9007199254740993.0000000001')
	row.set('TAX', '0.00')
	mut invalid_native := false
	native.put_row(mut db, 'LEDGER', 'native'.bytes(), row, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'invalid native scale' }) or {
		assert err.msg().contains('invalid fixed-point'), err.msg()
		invalid_native = true
	}
	assert invalid_native
	row.set('TAX', '0.000')
	native.put_row(mut db, 'LEDGER', 'native'.bytes(), row, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'native fixed-point row' })!
	sql = open(root, 'main', 'main')!

	mut result := sql.query('SELECT amount, tax FROM ledger WHERE amount > CAST(9007199254740993 AS BIGINT) ORDER BY amount')!
	first := result.next() or { panic('missing exact comparison match') }
	assert first.get('AMOUNT')!.str() == '9007199254740993.0000000001'
	assert first.get('AMOUNT')!.typ.typ == .is_decimal
	assert first.get('AMOUNT')!.typ.size == 38
	assert first.get('TAX')!.fixed_point_text() == '0.000'
	assert (result.next() or { panic('missing large decimal') }).get('AMOUNT')!.str() ==
		'1234567890123456789012345678.1234567891'
	assert result.next() == none

	for invalid in [
		'INSERT INTO ledger VALUES (4, 1, 1)',
		"INSERT INTO ledger VALUES (4, 'invalid', 0)",
		'CREATE TABLE bad_scale (id BIGINT, rate NUMERIC(3,65539), PRIMARY KEY (id))',
	] {
		mut rejected := false
		sql.query(invalid) or {
			assert err.code() == vsql.sqlstate_to_int('22003'), err.msg()
			rejected = true
		}
		assert rejected
	}
	mut insert := sql.prepare('INSERT INTO ledger VALUES (4, :amount, 0)')!
	mut rejected_nan := false
	insert.query({
		'amount': vsql.new_double_precision_value(math.nan())
	}) or {
		assert err.code() == vsql.sqlstate_to_int('22003'), err.msg()
		rejected_nan = true
	}
	assert rejected_nan
	result = sql.query('SELECT id FROM ledger WHERE id = 4')!
	assert result.next() == none
}

fn test_sql_exact_aggregates_keep_precision_in_grouped_and_empty_queries() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-exact-agg-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query('CREATE TABLE ledger (id BIGINT, "bucket.code" VARCHAR(16), amount DECIMAL(38, 10), fee NUMERIC(3, 1), PRIMARY KEY (id))')!
	sql.query("INSERT INTO ledger VALUES (1, 'main', 1000000000000000000000000001.0000000001, 99.9), (2, 'main', -1000000000000000000000000000.0000000000, 99.9), (3, 'main', NULL, NULL), (4, 'empty', NULL, NULL)")!

	mut result := sql.query('SELECT "bucket.code", sum(amount) AS total, avg(amount) AS mean, min(amount) AS low, max(amount) AS high, sum(fee) AS fees, count(amount) AS measured FROM ledger GROUP BY "bucket.code" ORDER BY "bucket.code"')!
	empty := result.next() or { panic('missing null group') }
	assert empty.get('TOTAL')!.is_null
	assert empty.get('MEAN')!.is_null
	assert empty.get('LOW')!.is_null
	assert empty.get('HIGH')!.is_null
	assert empty.get_int('MEASURED')! == 0
	group := result.next() or { panic('missing non-null group') }
	assert group.get_string('bucket.code')! == 'main'
	assert group.get('TOTAL')!.fixed_point_text() == '1.0000000001'
	assert group.get('MEAN')!.fixed_point_text() == '0.50000000005000000000000000'
	assert group.get('LOW')!.fixed_point_text() == '-1000000000000000000000000000.0000000000'
	assert group.get('HIGH')!.fixed_point_text() == '1000000000000000000000000001.0000000001'
	assert group.get('FEES')!.fixed_point_text() == '199.8'
	assert group.get_int('MEASURED')! == 2
	assert result.next() == none

	result = sql.query('SELECT sum(amount) AS total, avg(amount) AS mean, count(*) AS found FROM ledger WHERE id = 99')!
	no_input := result.next() or { panic('missing empty aggregate result') }
	assert no_input.get('TOTAL')!.is_null
	assert no_input.get('MEAN')!.is_null
	assert no_input.get_int('FOUND')! == 0
	assert result.next() == none

	result = sql.query('SELECT "bucket.code", sum(amount) FROM ledger WHERE id = 99 GROUP BY "bucket.code"')!
	assert result.next() == none
	sql.query('CREATE TABLE tiny (id BIGINT, amount NUMERIC(20, 20), PRIMARY KEY (id))')!
	sql.query('INSERT INTO tiny VALUES (1, 0.00000000000000000001), (2, 0)')!
	result = sql.query('SELECT avg(amount) AS mean FROM tiny')!
	tiny := (result.next() or { panic('missing tiny average') }).get('MEAN')!
	assert tiny.str() == '0.000000000000000000005'
	assert tiny.typ.scale == 36
}
