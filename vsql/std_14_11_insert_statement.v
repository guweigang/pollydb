module vsql

import time

// ISO/IEC 9075-2:2016(E), 14.11, <insert statement>
//
// Create new rows in a table.

struct InsertStatement {
	table_name    Identifier
	columns       []Identifier
	values        []ContextuallyTypedRowValueConstructor
	query         ?QueryExpression
	returning     ?SelectList
	conflict      ?InsertConflict
	defaults_only bool
}

fn (stmt InsertStatement) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()

	table_name := conn.resolve_table_identifier(stmt.table_name, false)!
	mut catalog := conn.catalogs[table_name.catalog_name] or {
		return sqlstate_3d000(table_name.catalog_name)
	}
	table := catalog.lookup_table(table_name)!
	target := if conflict := stmt.conflict {
		mut backend := catalog.backend or {
			return error_with_code('ON CONFLICT requires an external storage backend', sqlstate_to_int('0A000'))
		}
		if conflict.constraint_name != '' {
			backend.conflict_constraint_columns(table, conflict.constraint_name)!
		} else {
			conflict.target_columns(table)!
		}
	} else {
		[]string{}
	}
	defaults := catalog.write_defaults(table, conn)!
	mut columns := stmt.columns.clone()
	if columns.len == 0 {
		columns = table.columns.map(it.name)
	}
	mut changes := if stmt.defaults_only {
		mut row := defaults.clone()
		if catalog.backend == none {
			fill_insert_columns(table, mut row)!
		}
		[RowChange{.insert, BackendRow{ values: row }}]
	} else if query := stmt.query {
		insert_query_changes(query, table, columns, defaults, params, catalog.backend == none, mut conn)!
	} else {
		mut values := []RowChange{cap: stmt.values.len}
		for constructor in stmt.values {
			row := build_insert_row(table, columns, constructor, defaults, params, catalog.backend == none, mut conn)!
			values << RowChange{.insert, BackendRow{ values: row }}
		}
		values
	}
	if conflict := stmt.conflict {
		mut backend := catalog.backend or {
			return error_with_code('ON CONFLICT requires an external storage backend', sqlstate_to_int('0A000'))
		}
		update := if conflict.do_update {
			?ConflictUpdate(conflict.compile_update(table, defaults, params, mut conn)!)
		} else {
			?ConflictUpdate(none)
		}
		changes = backend.resolve_insert_conflicts(table, changes, target, update)!
	}
	if catalog.backend != none {
		return catalog.change_result(table, changes, stmt.returning, 'INSERT ${changes.len}', params, mut conn, elapsed_parse, t)
	}
	if stmt.returning != none {
		return unsupported_returning()
	}
	for change in changes {
		catalog.storage.write_row(mut new_row(change.row.values), table)!
	}
	return new_result_msg('INSERT ${changes.len}', elapsed_parse, t.elapsed())
}

// Stage the source as a single set before applying changes. Read projected
// values by position because source columns can have identical labels.
fn insert_query_changes(query QueryExpression, table Table, columns []Identifier, defaults map[string]Value, params map[string]Value, fill_missing bool, mut conn Connection) ![]RowChange {
	mut plan := create_query_expression_plan(query, params, mut conn, Correlation{})!
	mut targets := []Column{cap: columns.len}
	mut names := map[string]bool{}
	for column in columns {
		target := conn.pg_resolve_column(table, column.sub_entity_name)!
		name := target.name.sub_entity_name
		if name in names {
			return sqlstate_42601('duplicate INSERT column ${name}')
		}
		names[name] = true
		targets << target
	}

	source_columns := plan.columns()
	if source_columns.len != targets.len {
		return sqlstate_42601('INSERT has ${targets.len} target columns and ${source_columns.len} source columns')
	}
	source := plan.read_source_values(params, mut conn)!
	mut changes := []RowChange{cap: source.len}
	for values in source {
		mut row := defaults.clone()
		for i, column in targets {
			row[column.name.sub_entity_name] = insert_value(column, values[i], mut conn)!
		}
		if fill_missing {
			fill_insert_columns(table, mut row)!
		}
		changes << RowChange{.insert, BackendRow{ values: row }}
	}
	return changes
}

fn insert_constructor_values(constructor ContextuallyTypedRowValueConstructor) []ContextuallyTypedRowValueConstructor {
	mut values := []ContextuallyTypedRowValueConstructor{}
	if constructor is []ContextuallyTypedRowValueConstructorElement {
		for element in constructor {
			match element {
				ValueExpression {
					match element {
						CommonValueExpression, BooleanValueExpression {
							values << ContextuallyTypedRowValueConstructor(element)
						}
					}
				}
				NullSpecification, DefaultSpecification {
					values << ContextuallyTypedRowValueConstructor(element)
				}
			}
		}
	} else {
		values << constructor
	}
	return values
}

fn build_insert_row(table Table, columns []Identifier, constructor ContextuallyTypedRowValueConstructor, defaults map[string]Value, params map[string]Value, fill_missing bool, mut conn Connection) !map[string]Value {
	values := insert_constructor_values(constructor)

	if columns.len < values.len {
		return sqlstate_42601('INSERT has more values than columns')
	}
	if columns.len > values.len {
		return sqlstate_42601('INSERT has less values than columns')
	}
	mut row := map[string]Value{}

	for i, column in columns {
		table_column := conn.pg_resolve_column(table, column.sub_entity_name)!
		column_name := table_column.name.sub_entity_name
		if column_name in row {
			return sqlstate_42601('duplicate INSERT column ${column_name}')
		}

		mut c := Compiler{
			conn:          conn
			params:        params
			null_type:     table_column.typ
			default_value: defaults[column_name] or { new_null_value(table_column.typ.typ) }
		}
		raw_value := values[i].compile(mut c)!.run(mut conn, Row{}, params)!

		row[column_name] = insert_value(table_column, raw_value, mut conn)!
	}

	for name, value in defaults {
		if name !in row {
			row[name] = value
		}
	}
	if fill_missing {
		fill_insert_columns(table, mut row)!
	}
	return row
}

fn insert_value(column Column, raw Value, mut conn Connection) !Value {
	name := column.name.sub_entity_name
	value := cast(mut conn, 'for column ${name}', raw, column.typ)!
	if value.is_null && column.not_null {
		return sqlstate_23502('column ${name}')
	}
	return value
}

fn fill_insert_columns(table Table, mut row map[string]Value) ! {
	// Fill in unspecified columns with NULL for the file engine.
	for col in table.columns {
		if col.name.sub_entity_name in row {
			continue
		}

		if col.not_null {
			return sqlstate_23502('column ${col.name}')
		}

		row[col.name.sub_entity_name] = new_null_value(col.typ.typ)
	}
}

fn (stmt InsertStatement) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	return sqlstate_42601('Cannot EXPLAIN INSERT')
}
