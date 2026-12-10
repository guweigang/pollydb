module vsql

import time

// ISO/IEC 9075-2:2016(E), 11.1, <schema definition>
//
// Define a schema.

struct SchemaDefinition {
	schema_name Identifier
	if_not_exists bool
}

fn (stmt SchemaDefinition) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()

	mut catalog := conn.catalog()
	schema_name := stmt.schema_name.schema_name
	if catalog.backend != none {
		conn.resolve_catalog_identifier(stmt.schema_name)!
	}

	if catalog.has_schema(schema_name)! || catalog.has_schema(conn.pg_previous_identifier(schema_name))! {
		if stmt.if_not_exists {
			return new_result_msg('CREATE SCHEMA 0', elapsed_parse, t.elapsed())
		}
		return sqlstate_42p06(schema_name)
	}
	if mut backend := catalog.backend {
		backend.create_schema(schema_name)!
	} else {
		catalog.storage.create_schema(schema_name)!
	}

	return new_result_msg('CREATE SCHEMA 1', elapsed_parse, t.elapsed())
}

fn (stmt SchemaDefinition) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	return sqlstate_42601('Cannot EXPLAIN CREATE SCHEMA')
}
