module vsql

import time

struct CreateIndexStatement {
	name   Identifier
	table  Identifier
	columns []Identifier
}

struct DropIndexStatement {
	name Identifier
}

fn (stmt CreateIndexStatement) execute(mut conn Connection, elapsed_parse time.Duration) !Result {
	timer := start_timer()
	table_name := conn.resolve_table_identifier(stmt.table, false)!
	name := conn.resolve_identifier(Identifier{
		...stmt.name
		catalog_name: if stmt.name.catalog_name == '' {
			table_name.catalog_name
		} else {
			stmt.name.catalog_name
		}
		schema_name:  if stmt.name.schema_name == '' {
			table_name.schema_name
		} else {
			stmt.name.schema_name
		}
	})
	if name.catalog_name != table_name.catalog_name || name.schema_name != table_name.schema_name {
		return sqlstate_42601('index and table must be in the same schema')
	}

	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		table := catalog.lookup_table(table_name)!
		mut columns := []Column{cap: stmt.columns.len}
		for id in stmt.columns {
			columns << table.column(id.sub_entity_name)!
		}
		backend.create_index(table, name, columns)!
		return new_result_msg('CREATE INDEX 1', elapsed_parse, timer.elapsed())
	}
	return error_with_code('index DDL requires an external storage backend', sqlstate_to_int('0A000'))
}

fn (stmt DropIndexStatement) execute(mut conn Connection, elapsed_parse time.Duration) !Result {
	timer := start_timer()
	name := conn.resolve_schema_identifier(stmt.name)!
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		backend.drop_index(name)!
		return new_result_msg('DROP INDEX 1', elapsed_parse, timer.elapsed())
	}
	return error_with_code('index DDL requires an external storage backend', sqlstate_to_int('0A000'))
}
