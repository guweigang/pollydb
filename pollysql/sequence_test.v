module pollysql

import os
import storage
import time
import vsql

fn read_test_sequence(mut connection vsql.Connection, name string) !i64 {
	mut rows := connection.query('VALUES NEXT VALUE FOR ${name}')!
	row := rows.next() or { return error('missing sequence result') }
	return row.get_int('COL1')
}

fn test_sql_sequence_ddl_and_allocation_follow_transaction_boundaries() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-sequence-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut first := open(root, 'main', 'main')!
	defer {
		first.close()
	}
	mut other := open(root, 'main', 'main')!
	defer {
		other.close()
	}
	first.query('CREATE SCHEMA sales')!
	first.query('BEGIN')!
	first.query('CREATE SEQUENCE sales.invoice START WITH 10 INCREMENT BY 2')!
	assert read_test_sequence(mut first, 'sales.invoice')! == 10
	assert other.catalog().sequences('SALES')!.len == 0
	first.query('ROLLBACK')!
	assert first.catalog().sequences('SALES')!.len == 0

	first.query('BEGIN')!
	first.query('CREATE SEQUENCE sales.invoice START WITH 10 INCREMENT BY 2')!
	assert read_test_sequence(mut first, 'sales.invoice')! == 10
	first.query('COMMIT')!
	other.query('EXPLAIN VALUES NEXT VALUE FOR sales.invoice')!
	assert read_test_sequence(mut other, 'sales.invoice')! == 12
	first.query('BEGIN')!
	assert read_test_sequence(mut first, 'sales.invoice')! == 14
	first.query('ROLLBACK')!
	assert read_test_sequence(mut other, 'sales.invoice')! == 16

	first.query('BEGIN')!
	first.query('ALTER SEQUENCE sales.invoice RESTART WITH 100 INCREMENT BY 3')!
	assert read_test_sequence(mut first, 'sales.invoice')! == 100
	assert read_test_sequence(mut other, 'sales.invoice')! == 18
	mut conflicted := false
	first.query('COMMIT') or {
		assert err.code() == 40001, err.msg()
		conflicted = true
	}
	assert conflicted
	first.query('ROLLBACK')!
	assert read_test_sequence(mut first, 'sales.invoice')! == 20

	first.query('ALTER SEQUENCE sales.invoice RESTART WITH 100 INCREMENT BY 3')!
	assert read_test_sequence(mut other, 'sales.invoice')! == 100
	assert read_test_sequence(mut first, 'sales.invoice')! == 103
	mut restricted := false
	first.query('DROP SCHEMA sales RESTRICT') or {
		assert err.code() == vsql.sqlstate_to_int('2BP01'), err.msg()
		restricted = true
	}
	assert restricted
	first.query('BEGIN')!
	first.query('DROP SEQUENCE sales.invoice')!
	assert first.catalog().sequences('SALES')!.len == 0
	first.query('ROLLBACK')!
	assert read_test_sequence(mut other, 'sales.invoice')! == 106
	first.query('DROP SCHEMA sales CASCADE')!
	first.query('CREATE SCHEMA sales')!
	first.query('CREATE SEQUENCE sales.invoice')!
	assert read_test_sequence(mut first, 'sales.invoice')! == 1
	first.query('CREATE TABLE sales.invoices (id BIGINT, PRIMARY KEY (id))')!
	first.query('INSERT INTO sales.invoices VALUES (NEXT VALUE FOR sales.invoice)')!
	mut invoices := first.query('SELECT id FROM sales.invoices')!
	assert (invoices.next() or { panic('missing invoice') }).get_int('ID')! == 2
	first.query('DROP SEQUENCE sales.invoice')!
	mut missing := false
	read_test_sequence(mut first, 'sales.invoice') or {
		assert err.code() == vsql.sqlstate_to_int('42P01'), err.msg()
		missing = true
	}
	assert missing
}

fn test_sql_sequence_cycles_and_checks_bigint_boundaries() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-sequence-limits-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut connection := open(root, 'main', 'main')!
	defer {
		connection.close()
	}
	connection.query('CREATE SEQUENCE seq START WITH 4 INCREMENT BY -2 MINVALUE 0 MAXVALUE 4 CYCLE')!
	for expected in [i64(4), 2, 0, 4] {
		assert read_test_sequence(mut connection, 'seq')! == expected
	}
	connection.query('CREATE SEQUENCE wide START WITH 9223372036854775807')!
	assert read_test_sequence(mut connection, 'wide')! == max_i64
	mut exhausted := false
	read_test_sequence(mut connection, 'wide') or {
		assert err.code() == vsql.sqlstate_to_int('2200H'), err.msg()
		exhausted = true
	}
	assert exhausted
}
