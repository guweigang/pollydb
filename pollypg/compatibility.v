// PostgreSQL compatibility functions exposed by the SQL session.
// Adapted from vsql, copyright 2021 Elliot Chance. See vsql/LICENSE.
module pollypg

import vsql

fn register_pg_functions(mut db vsql.Connection) ! {
	db.register_function('version() varchar', pg_version)!
	db.register_function('current_setting(varchar) varchar', pg_current_setting)!
}

fn pg_version(a []vsql.Value) !vsql.Value {
	// TODO(elliotchance): Is it worth returning a better value here?
	return vsql.new_varchar_value('PostgreSQL 9.3.10 on x86_64-unknown-linux-gnu, compiled by gcc (Ubuntu 4.8.2-19ubuntu1) 4.8.2, 64-bit')
}

fn pg_current_setting(a []vsql.Value) !vsql.Value {
	return vsql.new_varchar_value('90310')
}

fn register_pg_database_identity(mut db vsql.Connection, database string, configured_names []string, list_names ?PgDatabaseNames) ! {
	names := if configured_names.len == 0 { [database] } else { configured_names.clone() }
	db.set_catalog_display_name(database)
	db.register_function('current_database() varchar', fn [database] (_ []vsql.Value) !vsql.Value {
		return vsql.new_varchar_value(database)
	})!
	db.register_virtual_schema('pg_catalog')!
	db.register_virtual_table('CREATE TABLE singlerow (x INTEGER)', fn (mut t vsql.VirtualTable) ! {
		t.next_values([vsql.new_integer_value(0)])
		t.done()
	})!
	provider := fn [names, list_names] (mut t vsql.VirtualTable) ! {
		visible := if list := list_names { list()! } else { names }
		for name in visible {
			t.next_values([vsql.new_varchar_value(name)])
		}
		t.done()
	}
	db.register_virtual_table('CREATE TABLE pg_database (datname VARCHAR(255))', provider)!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_database (datname VARCHAR(255))', provider)!
}
