module vsql

struct WriteAssignment {
	column Column
	expr   CompileResult
}

fn (table Table) with_relation_name(name Identifier) Table {
	return Table{
		...table
		name:    name
		columns: table.columns.map(Column{
			...it
			name: Identifier{ ...name, sub_entity_name: it.name.sub_entity_name }
		})
	}
}

fn compile_write_assignment(column Column, value UpdateSource, defaults map[string]Value, mut compiler Compiler) !WriteAssignment {
	compiler.null_type = column.typ
	compiler.default_value = defaults[column.name.sub_entity_name] or { new_null_value(column.typ.typ) }
	expr := match value {
		ValueExpression { value.compile(mut compiler)! }
		NullSpecification { value.compile(mut compiler)! }
		DefaultSpecification { value.compile(mut compiler)! }
	}
	if expr.contains_agg {
		return sqlstate_42601('aggregate functions are not allowed in a write assignment')
	}
	compiler.conn.hint_pg_parameter_type(expr.parameter_name, column.typ)!
	return WriteAssignment{column, expr}
}

fn compile_write_assignments(table Table, values map[string]UpdateSource, defaults map[string]Value, mut compiler Compiler) ![]WriteAssignment {
	mut assignments := []WriteAssignment{cap: values.len}
	for name, value in values {
		assignments << compile_write_assignment(table.column(name)!, value, defaults, mut compiler)!
	}
	return assignments
}

fn compile_write_predicate(condition BooleanValueExpression, label string, mut compiler Compiler) !CompileResult {
	compiler.null_type = none
	compiled := condition.compile(mut compiler)!
	if compiled.contains_agg {
		return sqlstate_42601('aggregate functions are not allowed in ${label}')
	}
	if compiled.typ.typ != .is_boolean {
		return sqlstate_42804('in ${label}', 'BOOLEAN', compiled.typ.str())
	}
	return compiled
}

fn evaluate_write_assignments(assignments []WriteAssignment, input Row, base map[string]Value, params map[string]Value, mut conn Connection) !map[string]Value {
	mut values := base.clone()
	for assignment in assignments {
		raw := assignment.expr.run(mut conn, input, params)!
		values[assignment.column.name.sub_entity_name] = insert_value(assignment.column, raw, mut conn)!
	}
	return values
}

// A source can emit repeated output labels. Read projected values in order
// before collapsing them into the named columns of the result row.
fn (mut plan Plan) read_source_values(params map[string]Value, mut conn Connection) ![][]Value {
	last := plan.operations.last()
	if last is ExprOperation {
		plan.operations.pop()
		projections := last.compile_projections()!
		rows := plan.execute([]Row{})!
		mut result := [][]Value{cap: rows.len}
		for row in rows {
			mut values := []Value{cap: projections.len}
			for projection in projections {
				values << projection.expr.run(mut conn, row, params)!
			}
			result << values
		}
		return result
	}

	columns := last.columns()
	rows := plan.execute([]Row{})!
	mut result := [][]Value{cap: rows.len}
	for row in rows {
		mut values := []Value{cap: columns.len}
		for column in columns {
			values << row.get(column.name.id())!
		}
		result << values
	}
	return result
}
