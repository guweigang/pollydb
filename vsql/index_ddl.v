module vsql

import time

struct CreateIndexStatement {
	name          Identifier
	table         Identifier
	method        string
	columns       []Identifier
	if_not_exists bool
}

struct DropIndexStatement {
	name Identifier
	if_exists bool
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

	method := stmt.method.to_upper_ascii()
	if method != '' && method !in ['BTREE', 'GIN'] {
		return error_with_code('access method "${stmt.method}" does not exist', sqlstate_to_int('42704'))
	}
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		if stmt.if_not_exists && catalog.sql_index_name_in_use(name)! {
			return new_result_msg('CREATE INDEX 0', elapsed_parse, timer.elapsed())
		}
		table := catalog.lookup_table(table_name)!
		mut columns := []Column{cap: stmt.columns.len}
		for id in stmt.columns {
			columns << conn.pg_resolve_column(table, id.sub_entity_name)!
		}
		backend.create_index(table, name, columns)!
		return new_result_msg('CREATE INDEX 1', elapsed_parse, timer.elapsed())
	}
	return error_with_code('index DDL requires an external storage backend', sqlstate_to_int('0A000'))
}

fn (stmt DropIndexStatement) execute(mut conn Connection, elapsed_parse time.Duration) !Result {
	timer := start_timer()
	name := conn.resolve_schema_identifier(stmt.name) or {
		if stmt.if_exists && err.code() == sqlstate_to_int('3F000') {
			return new_result_msg('DROP INDEX 0', elapsed_parse, timer.elapsed())
		}
		return err
	}
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		backend.drop_index(name) or {
			if stmt.if_exists && err.code() == sqlstate_to_int('42704') {
				return new_result_msg('DROP INDEX 0', elapsed_parse, timer.elapsed())
			}
			return err
		}
		return new_result_msg('DROP INDEX 1', elapsed_parse, timer.elapsed())
	}
	return error_with_code('index DDL requires an external storage backend', sqlstate_to_int('0A000'))
}

fn (catalog CatalogConnection) sql_index_name_in_use(name Identifier) !bool {
	for relation in catalog.relation_catalog()! {
		if relation.table.name.schema_name != name.schema_name {
			continue
		}
		if relation.table.name.entity_name == name.entity_name
			|| (relation.table.primary_key.len > 0 && relation.table.primary_constraint_name() == name.entity_name)
			|| relation.details.indexes.any(it.name == name.entity_name)
			|| relation.details.constraints.any(it.kind == 'u' && it.name == name.entity_name) {
			return true
		}
	}
	return catalog.view_names().any(it.schema_name == name.schema_name && it.entity_name == name.entity_name)
}
