module vsql

struct InPredicate {
	value   RowValueConstructorPredicand
	items   []ValueExpression
	negated bool
	query   ?&QueryExpression
}

fn untyped_membership_null() RowValueConstructorPredicand {
	return RowValueConstructorPredicand(BooleanPredicand(NonparenthesizedValueExpressionPrimary(ValueSpecification(new_null_value(.is_varchar)))))
}

fn (e InPredicate) pstr(params map[string]Value) string {
	op := if e.negated { 'NOT IN' } else { 'IN' }
	if e.query != none {
		return '${e.value.pstr(params)} ${op} (subquery)'
	}
	return '${e.value.pstr(params)} ${op} (${e.items.map(it.pstr(params)).join(', ')})'
}

fn (e InPredicate) compile(mut c Compiler) !CompileResult {
	left := e.value.compile(mut c)!
	if query := e.query {
		return e.compile_query(left, query, mut c)
	}
	items := e.items.map(it.compile(mut c)!)
	negated := e.negated
	return CompileResult{
		typ:          new_type('BOOLEAN', 0, 0)
		contains_agg: left.contains_agg || items.any(it.contains_agg)
		run:          fn [left, items, negated] (mut conn Connection, row Row, vals map[string]Value) !Value {
			value := left.run(mut conn, row, vals)!
			mut unknown := false
			for item in items {
				result := compare(value, item.run(mut conn, row, vals)!)!
				if result == .is_equal {
					return new_boolean_value(!negated)
				}
				unknown = unknown || result == .is_unknown
			}
			return if unknown { new_unknown_value() } else { new_boolean_value(negated) }
		}
	}
}

fn (e InPredicate) compile_query(left CompileResult, query &QueryExpression, mut c Compiler) !CompileResult {
	mut plan, mut scope := compile_subquery(query, mut c)!
	columns := plan.columns()
	if columns.len != 1 {
		return sqlstate_42601('IN subquery must return exactly one column')
	}
	column := columns[0]
	c.conn.hint_pg_parameter_type(left.parameter_name, column.typ)!
	operand := e.value
	primary := if operand is CommonValueExpression {
		scan_value_primary(ValueExpression(operand))
	} else {
		scan_primary(operand)
	}
	coerce_literal := if literal := primary {
		membership_literal_needs_cast(literal, column.typ)
	} else {
		false
	}
	mut unresolved := false
	if inference := c.conn.pg_inference {
		unresolved = left.parameter_name in inference.unresolved
	}
	if !coerce_literal && !unresolved && !membership_types_match(left.typ, column.typ) {
		return sqlstate_42883('operator does not exist: ${left.typ} = ${column.typ}')
	}
	name := column.name.sub_entity_name
	target := column.typ
	negated := e.negated
	return CompileResult{
		typ:          new_type('BOOLEAN', 0, 0)
		contains_agg: left.contains_agg
		run:          fn [left, name, negated, target, coerce_literal, mut scope, mut plan] (mut conn Connection, row Row, params map[string]Value) !Value {
			mut value := left.run(mut conn, row, params)!
			if coerce_literal {
				value = cast(mut conn, 'for IN', value, target)!
			}
			scope.row = row
			mut unknown := false
			for candidate in plan.execute([]Row{})! {
				result := compare(value, candidate.get(name)!)!
				if result == .is_equal {
					return new_boolean_value(!negated)
				}
				unknown = unknown || result == .is_unknown
			}
			return if unknown { new_unknown_value() } else { new_boolean_value(negated) }
		}
	}
}

fn membership_literal_needs_cast(operand NonparenthesizedValueExpressionPrimary, target Type) bool {
	if operand is ValueSpecification {
		if operand is Value {
			return operand.is_null || (operand.typ.typ == .is_character && !target.uses_string())
		}
	}
	return false
}

fn membership_types_match(left Type, right Type) bool {
	return left.typ == right.typ || (left.typ.is_number() && right.typ.is_number())
		|| (left.uses_string() && right.uses_string())
		|| (left.typ.is_datetime() && right.typ.is_datetime())
}

struct ExistsPredicate {
	query &QueryExpression
}

fn (e ExistsPredicate) pstr(_ map[string]Value) string {
	return 'EXISTS (subquery)'
}

fn (e ExistsPredicate) compile(mut c Compiler) !CompileResult {
	mut plan, mut scope := compile_subquery(e.query, mut c)!
	// Ordering never affects existence. Projection only affects it when a
	// DISTINCT result is paginated with an offset.
	plan.operations = plan.operations.filter(it !is OrderOperation
		&& !(it is ExprOperation && (!it.distinct || e.query.offset == none)))
	return CompileResult{
		typ:          new_type('BOOLEAN', 0, 0)
		contains_agg: false
		run:          fn [mut plan, mut scope] (mut _ Connection, row Row, _ map[string]Value) !Value {
			scope.row = row
			return new_boolean_value(plan.has_row()!)
		}
	}
}

fn (mut plan Plan) has_row() !bool {
	if source := plan.backend_source() {
		mut cursor := plan.compile_backend_scan(source)!
		if cursor.consumed == plan.operations.len {
			_, found := cursor.next()!
			return found
		}
	}
	return plan.execute([]Row{})!.len > 0
}
