module vsql

import time

struct ReturningClause {
	select_list ?SelectList
}

fn unsupported_returning() IError {
	return error_with_code('RETURNING requires an external storage backend', sqlstate_to_int('0A000'))
}

fn (mut catalog CatalogConnection) change_result(table Table, changes []RowChange, returning ?SelectList, message string, params map[string]Value, mut conn Connection, elapsed_parse time.Duration, timer Timer) !Result {
	return catalog.change_result_scoped(table, table, changes, returning, message, params,
		mut conn, elapsed_parse, timer)
}

fn (mut catalog CatalogConnection) change_result_scoped(table Table, projection_table Table, changes []RowChange, returning ?SelectList, message string, params map[string]Value, mut conn Connection, elapsed_parse time.Duration, timer Timer) !Result {
	mut backend := catalog.backend or { return unsupported_returning() }
	if select_list := returning {
		tables := {
			projection_table.name.id(): projection_table
		}
		operation := new_expr_operation(mut conn, params, select_list, tables)!
		projections := operation.compile_projections()!
		if projections.any(it.expr.contains_agg) {
			return sqlstate_42601('aggregate functions are not allowed in RETURNING')
		}
		affected := backend.apply(table, changes, true)!
		mut rows := []Row{cap: affected.len}
		for stored in affected {
			row := stored.sql_row(projection_table)!
			rows << project_sql_row(projections, mut conn, row, params)!
		}
		return new_result(operation.columns(), rows, elapsed_parse, timer.elapsed())
	}
	_ = backend.apply(table, changes, false)!
	return new_result_msg(message, elapsed_parse, timer.elapsed())
}
