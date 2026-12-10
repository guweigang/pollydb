module vsql

import time

// ISO/IEC 9075-2:2016(E), 11.31, <drop table statement>
//
// Destroy a table.

struct DropTableStatement {
	table_name Identifier
	if_exists bool
}

fn (stmt DropTableStatement) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()

	mut catalog := conn.catalog()
	table_name := conn.resolve_table_identifier(stmt.table_name, false) or {
		if stmt.if_exists && err.code() in [sqlstate_to_int('42P01'), sqlstate_to_int('3F000')] {
			resolved := conn.resolve_identifier(stmt.table_name)
			name := conn.pg_catalog_relation_name(catalog, resolved)!
			if _ := catalog.lookup_view(name) {
				return error_with_code('${name} is a view', sqlstate_to_int('42809'))
			}
			return new_result_msg('DROP TABLE 0', elapsed_parse, t.elapsed())
		}
		return err
	}

	if mut backend := catalog.backend {
		table := catalog.lookup_table(table_name)!
		backend.drop_table(table)!
		return new_result_msg('DROP TABLE 1', elapsed_parse, t.elapsed())
	}

	// TODO(elliotchance): Also delete rows. See
	//  https://github.com/elliotchance/vsql/issues/65.
	catalog.storage.delete_table(table_name.storage_id(), catalog.storage.tables[table_name.storage_id()].tid)!

	return new_result_msg('DROP TABLE 1', elapsed_parse, t.elapsed())
}

fn (stmt DropTableStatement) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	return sqlstate_42601('Cannot EXPLAIN DROP TABLE')
}
