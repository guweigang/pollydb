module vsql

import time

// ISO/IEC 9075-2:2016(E), 14.14, <update statement: searched>
//
// Update rows of a table.

struct UpdateStatementSearched {
	table_name Identifier
	set        map[string]UpdateSource
	where      ?BooleanValueExpression
	returning  ?SelectList
}

// UPDATE under MVCC works by actually executing a DELETE and an INSERT on the
// record to be updated. There are two important caveats for this:
//
// 1. If there is already two versions that exist for the record, UPDATE will
// return a SQLSTATE 40001 serialization failure to prevent multiple in-flight
// transactions form holding different modified version of the same semantic
// row. Clients that receive this error should retry the entire transaction.
//
// 2. If there are two versions that exist for a record but the in-flight
// version that exists belongs to this transaction we must avoid the
// DELETE/INSERT and only update the specific version that belongs to this
// transaction.
fn (stmt UpdateStatementSearched) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()

	mut c := Compiler{
		conn:   conn
		params: params
	}
	mut plan := create_plan(stmt, params, mut conn)!
	mut rows := plan.execute([]Row{})!
	mut table_name := conn.resolve_table_identifier(stmt.table_name, false)!
	mut catalog := conn.catalogs[table_name.catalog_name] or { return sqlstate_3d000(table_name.catalog_name) }
	table := catalog.lookup_table(table_name)!
	defaults := catalog.write_defaults(table, conn)!
	if stmt.returning != none && catalog.backend == none {
		return unsupported_returning()
	}
	mut changes := []RowChange{}

	mut modify_count := 0
	for mut row in rows {
		mut did_modify := false

		// When creating a new row make sure we also carry across the internal
		// ID. This allows the underlying storage to indentify it as a different
		// version of the same semantic row. We also need to maintain the
		// original tid for the storage to know which version is frozen.
		mut row2 := new_row(row.data.clone())
		row2.id = row.id
		row2.tid = row.tid

		for requested, v in stmt.set {
			table_column := conn.pg_resolve_column(table, requested)!
			column_name := table_column.name.sub_entity_name
			c.context = Identifier{
				catalog_name: table_column.name.catalog_name
				schema_name:  table_column.name.schema_name
				entity_name:  table.name.entity_name
			}

			raw_value := match v {
				ValueExpression {
					v.compile(mut c)!.run(mut conn, row, params)!
				}
				NullSpecification {
					new_null_value(table_column.typ.typ)
				}
				DefaultSpecification {
					defaults[column_name] or { new_null_value(table_column.typ.typ) }
				}
			}

			if table_column.not_null && raw_value.is_null {
				return sqlstate_23502('column ${column_name}')
			}

			// Unlike most comparisons we have to treat NULL like a known value
			// for this particular case because we want NULL to be set in cases
			// where the value wasn't NULL.
			//
			// TODO(elliotchance): This has the side effect that NULL being
			//  replaced with NULL is true, which is unnecessary, even if the
			//  logic is a bit murky.
			column_id := table_column.name.id()
			value := cast(mut conn, 'for column ${column_name}', raw_value, table_column.typ)!
			cmp := compare(row.data[column_id], value)!
			if cmp != .is_equal {
				did_modify = true
				row2.data[column_id] = value
			}
		}

		if did_modify || conn.pg_identifiers {
			modify_count++
		}
		if did_modify {
			// To be able to write the row back we need to clean the column names.
			if catalog.backend != none {
				changes << RowChange{.update, row2.backend_row(table, true)}
			} else {
				catalog.storage.update_row(mut row.for_storage(), mut row2.for_storage(), table)!
			}
		} else if stmt.returning != none {
			changes << RowChange{.keep, row.backend_row(table, true)}
		}
	}

	// There is a case where no records were updated. The potential problem is
	// that the field assignments might be wrong, but we never knew they were
	// wrong (because we never actually evaluated them for any rows). So if
	// nothing was match, we do a dummy match just to catch errors that would
	// otherwise not be caught.
	//
	// We could do this before the UPDATE to catch the error earlier, but that
	// comes at the cost of evaulating the row when we might not need to.
	if rows.len == 0 {
		empty_row := new_empty_row(table.columns, '')
		for requested, v in stmt.set {
			table_column := conn.pg_resolve_column(table, requested)!
			column_name := table_column.name.sub_entity_name
			match v {
				ValueExpression {
					raw_value := v.compile(mut c)!.run(mut conn, empty_row, params)!
					value := cast(mut conn, 'for column ${column_name}', raw_value, table_column.typ)!

					if table_column.not_null && value.is_null {
						return sqlstate_23502('column ${column_name}')
					}
				}
				NullSpecification {
					if table_column.not_null {
						return sqlstate_23502('column ${column_name}')
					}
				}
				DefaultSpecification {
					value := defaults[column_name] or { new_null_value(table_column.typ.typ) }
					if table_column.not_null && value.is_null {
						return sqlstate_23502('column ${column_name}')
					}
				}
			}
		}
	}

	if catalog.backend != none {
		return catalog.change_result(table, changes, stmt.returning, 'UPDATE ${modify_count}', params, mut conn, elapsed_parse, t)
	}
	return new_result_msg('UPDATE ${modify_count}', elapsed_parse, t.elapsed())
}

fn (stmt UpdateStatementSearched) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	mut plan := create_plan(stmt, params, mut conn)!

	return plan.explain(elapsed_parse)
}
