module pollypg

import core
import vsql

@[heap]
struct CatalogAuditTestState {
mut:
	checks int
	groups [][]vsql.SqlAccessOutcome
}

fn test_catalog_batch_persists_outcomes_together_after_revocation() ! {
	mut db := vsql.open_memory()!
	defer { db.close() }
	db.query('BEGIN')!
	mut state := &CatalogAuditTestState{}
	db.set_access_handler(fn [mut state] (_ vsql.SqlAccess) ! {
		state.checks++
		if state.checks >= 2 {
			return pg_error('42501', 'access revoked')
		}
	})
	db.set_access_batch_result_handler(fn [mut state] (outcomes []vsql.SqlAccessOutcome) ! {
		state.groups << outcomes.clone()
	})
	probe := "SELECT schema_name FROM information_schema.schemata WHERE schema_name NOT LIKE 'pg!_%' ESCAPE '!' AND schema_name <> 'information_schema' ORDER BY schema_name"
	source := [catalog_search_path_probe, probe, probe, probe].join(';')
	mut cache := core.FifoCache[PgCatalogBatch]{ capacity: 1 }
	reply := pg_catalog_batch(mut db, 'test_database', source, PgObjectCatalogIdentity{}, mut cache)!
	assert reply.results.len == 3
	assert reply.results.last().sqlstate == '42501'
	assert state.checks == 2
	assert state.groups.len == 1
	assert state.groups[0].map(it.allowed) == [true, false]
	assert state.groups[0].all(it.access.branch == 'main' && it.timestamp > 0)
}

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
		'PollyDB (PostgreSQL 16.6 wire compatibility)'
	assert (results[1].next() or { panic('missing version number') }).get_string('COL1')! == pg_server_version_num
	assert (results[2].next() or { panic('missing projected version number') }).get_string('VER_NUM')! == pg_server_version_num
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

fn test_pg_startup_batch_returns_typed_catalog_probes_and_restores_schema() ! {
	mut db := vsql.open_memory()!
	defer { db.close() }
	db.use_pg_identifiers()
	register_pg_catalog(mut db, 0)!
	schema := db.current_schema_name()
	source := [
		pg_startup_current_schema,
		catalog_search_path_probe,
		pg_startup_database_version,
		pg_startup_optional_catalogs,
		pg_startup_postgis,
		pg_startup_enum_types,
		pg_startup_vector_types,
		'set statement_timeout = 60000',
		pg_startup_sync_scan,
	].join(';')
	mut cache := core.FifoCache[PgCatalogBatch]{ capacity: 1 }
	assert cache.get(source) == none
	batch := pg_catalog_batch(mut db, 'test_database', source, PgObjectCatalogIdentity{}, mut cache)!
	assert cache.get(source) != none
	cached := pg_catalog_batch(mut db, 'changed_database', source, PgObjectCatalogIdentity{}, mut cache)!
	assert cached.results[2].rows[0].map(it.value) == ['changed_database', pg_server_version_num]
	assert batch.results.len == 9
	assert batch.results.all(it.sqlstate == '')
	assert batch.results[0].fields[0].oid == 19
	assert batch.results[1].tag == 'SET'
	assert batch.results[2].rows[0].map(it.value) == ['test_database', pg_server_version_num]
	assert batch.results[4].fields.map(it.oid) == [26, 19]
	assert batch.results[5].fields.map(it.oid) == [25, 25, 19]
	assert batch.results[8].rows.len == 0
	assert db.current_schema_name() == schema
	assert db.pg_transaction_status() == `I`
}
