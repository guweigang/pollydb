module vsql

struct InsertConflictClause {
	conflict ?InsertConflict
}

struct InsertConflict {
	target      []Identifier
	constraint_name string
	do_update   bool
	assignments map[string]UpdateSource
	condition   ?BooleanValueExpression
}

pub type ConflictUpdate = fn (current BackendRow, proposed BackendRow) !(BackendRow, bool)

fn (conflict InsertConflict) target_columns(table Table) ![]string {
	mut columns := []string{cap: conflict.target.len}
	for target in conflict.target {
		name := target.sub_entity_name
		_ = table.column(name)!
		if name in columns {
			return sqlstate_42601('duplicate conflict target column: ${name}')
		}
		columns << name
	}
	return columns
}

fn (conflict InsertConflict) compile_update(table Table, defaults map[string]Value, params map[string]Value, mut conn Connection) !ConflictUpdate {
	excluded_name := Identifier{ entity_name: 'EXCLUDED' }
	if table.name.entity_name == excluded_name.entity_name {
		return error_with_code('the name EXCLUDED is reserved in an upsert update', sqlstate_to_int('42702'))
	}
	excluded := table.with_relation_name(excluded_name)
	mut compiler := Compiler{
		conn:              conn
		params:            params
		tables:            {
			table.name.id():    table
			excluded.name.id(): excluded
		}
		unqualified_table: table.name.id()
	}

	assignments := compile_write_assignments(table, conflict.assignments, defaults, mut compiler)!
	condition := if predicate := conflict.condition {
		?CompileResult(compile_write_predicate(predicate, 'ON CONFLICT', mut compiler)!)
	} else {
		?CompileResult(none)
	}
	return fn [table, excluded, assignments, condition, params, mut conn] (current BackendRow, proposed BackendRow) !(BackendRow, bool) {
		mut input := current.sql_row(table)!
		proposed_row := proposed.sql_row(excluded)!
		for name, value in proposed_row.data {
			input.data[name] = value
		}
		if filter := condition {
			if !is_true_predicate(filter.run(mut conn, input, params)!)! {
				return BackendRow{}, false
			}
		}
		values := evaluate_write_assignments(assignments, input, current.values, params, mut conn)!
		return BackendRow{ key: current.key, values: values }, true
	}
}
