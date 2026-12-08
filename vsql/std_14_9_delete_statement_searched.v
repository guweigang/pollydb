module vsql

import time

// ISO/IEC 9075-2:2016(E), 14.9, <delete statement: searched>
//
// Delete rows of a table.

struct DeleteStatementSearched {
	table_name Identifier
	where      ?BooleanValueExpression
	returning  ?SelectList
}

fn (stmt DeleteStatementSearched) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	mut plan := create_plan(stmt, params, mut conn)!

	return plan.explain(elapsed_parse)
}

fn (stmt DeleteStatementSearched) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()

	mut table_name := conn.resolve_table_identifier(stmt.table_name, false)!
	mut plan := create_plan(stmt, params, mut conn)!
	mut rows := plan.execute([]Row{})!

	mut catalog := conn.catalogs[table_name.catalog_name] or { return sqlstate_3d000(table_name.catalog_name) }
	if catalog.backend != none {
		table := catalog.lookup_table(table_name)!
		return catalog.change_result(table, rows.map(RowChange{.delete, it.backend_row(table, true)}), stmt.returning, 'DELETE ${rows.len}', params, mut conn, elapsed_parse, t)
	}

	if stmt.returning != none {
		return unsupported_returning()
	}

	for mut row in rows {
		// for_storage() here is important because it will strip the qualified
		// identifiers down to just their names used in storage.
		catalog.storage.delete_row(table_name.storage_id(), mut row.for_storage())!
	}

	return new_result_msg('DELETE ${rows.len}', elapsed_parse, t.elapsed())
}
