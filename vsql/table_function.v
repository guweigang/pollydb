module vsql

pub struct TableFunctionRequest {
pub:
	name   string
	schema string
	args   []Value
}

pub struct TableFunctionPlan {
pub:
	columns []Column
	detail  string
}

struct TableFunctionOperation {
	request  TableFunctionRequest
	table    Table
	detail   string
	security ?SecurityHandler
mut:
	catalog &CatalogConnection
}

fn new_table_function_operation(call RoutineInvocation, alias Correlation, params map[string]Value, mut conn Connection) !TableFunctionOperation {
	mut compiler := Compiler{ conn: conn, params: params }
	mut args := []Value{cap: call.args.len}
	for i, argument in call.args {
		if i == 0 && (call.function_name == 'DEREF' || (call.function_name == 'POLLY_HISTORY' && call.args.len == 2)) {
			if primary := scan_value_primary(argument) {
				if primary is RoutineInvocation && primary.function_name == 'POLLY_MAKE_REF' {
					for part in primary.args {
						scalar_scan_constant(part, mut compiler) or {
							return sqlstate_42601('inline REF requires literal or parameter keys and commits')
						}
					}
					compiled := primary.compile(mut compiler)!
					args << compiled.run(mut conn, Row{}, params)!
					continue
				}
			}
		}
		if call.function_name in ['POLLY_CROSS_MERGE_PREVIEW', 'POLLY_MERGE_PREVIEW', 'POLLY_MERGE_CONFLICTS', 'POLLY_COMMIT']
			|| security_query_plan(call.function_name) != none {
			primary := scan_value_primary(argument) or {
				return sqlstate_42601('repository function arguments must be literals or parameters')
			}
			if primary !is ValueSpecification {
				return sqlstate_42601('repository function arguments must be literals or parameters')
			}
			compiled := primary.compile(mut compiler)!
			if compiled.parameter_name != '' {
				conn.hint_pg_parameter(compiled.parameter_name, if call.function_name == 'POLLY_AUDIT_LOG' && i == 1 {
					.is_integer
				} else {
					.is_varchar
				})!
			}
			args << compiled.run(mut conn, Row{}, params)!
			continue
		}
		value := scalar_scan_constant(argument, mut compiler) or {
			return sqlstate_42601('table function arguments must be non-NULL literals or parameters')
		}
		args << value
	}
	return plan_table_function(TableFunctionRequest{
		name:   call.function_name
		schema: conn.current_schema
		args:   args
	}, alias, mut conn)
}

struct SnapshotTableReference {
	table  Identifier
	commit ValueSpecification
}

fn new_snapshot_table_operation(reference SnapshotTableReference, alias Correlation, params map[string]Value, mut conn Connection) !TableFunctionOperation {
	resolved := conn.resolve_schema_identifier(reference.table)!
	// Match ordinary SELECT for pre-existing quoted lowercase table names.
	table := if conn.pg_identifiers && resolved.catalog_name == conn.current_catalog {
		conn.pg_catalog_relation_name(conn.catalog(), resolved)!
	} else {
		resolved
	}
	mut compiler := Compiler{ conn: conn, params: params }
	commit := reference.commit.compile(mut compiler)!.run(mut conn, Row{}, params)!
	if commit.is_null || !commit.typ.uses_string() {
		return sqlstate_42601('AS OF COMMIT requires a commit ID')
	}
	binding := if alias.name.sub_entity_name != '' {
		alias
	} else {
		Correlation{ name: Identifier{ sub_entity_name: table.entity_name } }
	}
	return plan_table_function(TableFunctionRequest{
		name:   '$POLLY_SNAPSHOT'
		schema: conn.current_schema
		args:   [new_varchar_value(table.str()), commit]
	}, binding, mut conn)
}

fn plan_table_function(request TableFunctionRequest, alias Correlation, mut conn Connection) !TableFunctionOperation {
	mut catalog := conn.catalog()
	security := if security_query_plan(request.name) != none {
		handler := conn.security_handler or {
			return error_with_code('PollyHub is unavailable on this connection', sqlstate_to_int('0A000'))
		}
		?SecurityHandler(handler)
	} else {
		?SecurityHandler(none)
	}
	plan := if value := security_query_plan(request.name) {
		value
	} else {
		mut backend := catalog.backend or {
			return error_with_code('table function requires a storage backend: ${request.name}', sqlstate_to_int('0A000'))
		}
		backend.describe_table_function(request)!
	}
	if alias.columns.len > plan.columns.len {
		return sqlstate_42601('table function has fewer columns than its alias list')
	}
	name := Identifier{
		entity_name: if alias.name.sub_entity_name != '' {
			alias.name.sub_entity_name
		} else {
			request.name
		}
	}
	mut columns := []Column{cap: plan.columns.len}
	mut used := map[string]bool{}
	for i, original in plan.columns {
		label := if i < alias.columns.len {
			alias.columns[i].sub_entity_name
		} else {
			original.name.sub_entity_name
		}
		if label in used {
			return sqlstate_42601('duplicate table function column alias: ${label}')
		}
		used[label] = true
		columns << Column{ ...original, name: Identifier{ ...name, sub_entity_name: label } }
	}
	return TableFunctionOperation{
		request:  request
		table:    Table{ name: name, columns: columns }
		detail:   plan.detail
		catalog:  catalog
		security: security
	}
}

fn (operation TableFunctionOperation) str() string {
	return if operation.request.name == '$POLLY_SNAPSHOT' {
		operation.detail
	} else {
		'${operation.request.name} ${operation.detail}'
	}
}

fn (operation TableFunctionOperation) columns() Columns {
	return operation.table.columns
}

fn (mut operation TableFunctionOperation) execute(_ []Row) ![]Row {
	if handler := operation.security {
		plan := security_query_plan(operation.request.name) or { return error('unknown security query') }
		mut rows := []Row{}
		for row in security_query(operation.request, handler)! {
			rows << operation.result_row(row, plan)!
		}
		return rows
	}
	mut backend := operation.catalog.backend or { return error('table function backend is unavailable') }
	plan := backend.describe_table_function(operation.request)!
	mut cursor := backend.open_table_function(operation.request)!
	mut rows := []Row{}
	for {
		row, found := cursor.next()!
		if !found {
			break
		}
		rows << operation.result_row(row, plan)!
	}
	return rows
}

fn (operation TableFunctionOperation) result_row(row BackendRow, plan TableFunctionPlan) !Row {
	mut data := map[string]Value{}
	for i, column in operation.table.columns {
		original := plan.columns[i].name.sub_entity_name
		data[column.name.id()] = row.values[original] or { return error('missing table function result column: ${original}') }
	}
	return Row{ id: row.key, data: data }
}

pub fn parse_table_function_identifier(name string, default_schema string) !Identifier {
	parsed := new_table_identifier(name)!
	return Identifier{
		...parsed
		schema_name: if parsed.schema_name == '' { default_schema } else { parsed.schema_name }
	}
}

fn computed_table_plan(operation TableFunctionOperation, condition ?BooleanValueExpression, params map[string]Value, conn &Connection) Plan {
	table := operation.table
	mut plan := Plan{}
	plan.operations << operation
	if where := condition {
		plan.operations << new_where_operation(where, params, conn, table.columns, {
			table.name.id(): table
		})
	}
	return plan
}
