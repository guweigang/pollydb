module pollypg

import vsql

fn test_pg_compatibility_is_registered_on_a_client_connection() ! {
	mut db := vsql.open_memory()!
	defer {
		db.close()
	}
	register_pg_functions(mut db)!
	register_pg_database_identity(mut db, 'vsql', [], none)!

	mut results := db.query_script("
		VALUES version();
		VALUES current_setting('server_version_num');
		SELECT * FROM (VALUES current_setting('server_version_num')) AS t1 (ver_num);
		SELECT datname FROM pg_database;
	")!
	assert (results[0].next() or { panic('missing version') }).get_string('COL1')! ==
		'PostgreSQL 9.3.10 on x86_64-unknown-linux-gnu, compiled by gcc (Ubuntu 4.8.2-19ubuntu1) 4.8.2, 64-bit'
	assert (results[1].next() or { panic('missing version number') }).get_string('COL1')! == '90310'
	assert (results[2].next() or { panic('missing projected version number') }).get_string('VER_NUM')! == '90310'
	assert (results[3].next() or { panic('missing virtual database row') }).get_string('DATNAME')! == 'vsql'

	mut rows := db.query(pg_simple_query('SELECT 42 AS answer;'))!
	assert (rows.next() or { panic('missing result row') }).get_int('ANSWER')! == 42
	assert rows.next() == none

	mut plain := vsql.open_memory()!
	defer {
		plain.close()
	}
	plain.query('VALUES version()') or {
		assert err.code() == vsql.sqlstate_to_int('42883')
		return
	}
	panic('plain SQL connection received PostgreSQL compatibility functions')
}

fn test_pg_parameters_and_catalog_are_read_from_the_sql_connection() ! {
	mut db := vsql.open_memory()!
	defer {
		db.close()
	}
	register_pg_catalog(mut db, 0)!
	db.query_script("CREATE TABLE entry (id BIGINT PRIMARY KEY, code VARCHAR(12)); INSERT INTO entry VALUES (7, '007');")!
	mut relation := db.query("SELECT relname FROM pg_catalog.pg_class WHERE relname='entry'")!
	assert (relation.next() or { panic('missing catalog relation') }).get_string('RELNAME')! == 'entry'
	mut stmt, count := db.prepare_pg("SELECT code FROM entry WHERE id=$1 AND code=$2 AND '$3'='$3'")!
	assert count == 2
	params := vsql.pg_parameters([vsql.new_bigint_value(7), vsql.new_varchar_value('007')])
	assert stmt.describe_query(params)!.len == 1
	mut rows := stmt.query(params)!
	assert (rows.next() or { panic('missing parameterized result') }).get_string('CODE')! == '007'
}
