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
	request TableFunctionRequest
	table   Table
	detail  string
mut:
	catalog &CatalogConnection
}

fn new_table_function_operation(call RoutineInvocation, alias Correlation, params map[string]Value, mut conn Connection) !TableFunctionOperation {
	mut compiler := Compiler{ conn: conn, params: params }
	mut args := []Value{cap: call.args.len}
	for argument in call.args {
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
	table := conn.resolve_schema_identifier(reference.table)!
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
	if mut backend := catalog.backend {
		plan := backend.describe_table_function(request)!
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
			request: request
			table:   Table{ name: name, columns: columns }
			detail:  plan.detail
			catalog: catalog
		}
	}
	return error_with_code('table function requires a storage backend: ${request.name}',
		sqlstate_to_int('0A000'))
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
	mut backend := operation.catalog.backend or { return error('table function backend is unavailable') }
	plan := backend.describe_table_function(operation.request)!
	mut cursor := backend.open_table_function(operation.request)!
	mut rows := []Row{}
	for {
		row, found := cursor.next()!
		if !found {
			break
		}
		mut data := map[string]Value{}
		for i, column in operation.table.columns {
			original := plan.columns[i].name.sub_entity_name
			data[column.name.id()] = row.values[original] or {
				return error('missing table function result column: ${original}')
			}
		}
		rows << Row{ id: row.key, data: data }
	}
	return rows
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
