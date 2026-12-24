module pollypg

import vsql

fn test_v_pg_repeatable_read_and_serializable_start() ! {
	mut db := vsql.open_memory()!
	defer { db.close() }
	db.use_pg_identifiers()

	db.query(pg_simple_query('BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ'))!
	mut rows := db.query('SHOW transaction_isolation')!
	assert (rows.next() or { panic('missing isolation') }).get_string('TRANSACTION_ISOLATION')! == 'repeatable read'
	db.query('ROLLBACK')!

	db.query(pg_simple_query('BEGIN TRANSACTION ISOLATION LEVEL SERIALIZABLE'))!
	rows = db.query('SHOW transaction_isolation')!
	assert (rows.next() or { panic('missing isolation') }).get_string('TRANSACTION_ISOLATION')! == 'serializable'
	db.query('ROLLBACK')!
}
