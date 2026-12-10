module vsql

// ISO/IEC 9075-2:2016(E), 6.12, <case expression>
//
// Specify a conditional value.

type CaseExpression = CaseExpressionCoalesce | CaseExpressionNullIf | CaseWhen

fn (e CaseExpression) pstr(params map[string]Value) string {
	return match e {
		CaseWhen { e.pstr(params) }
		CaseExpressionNullIf {
			'NULLIF(${e.a.pstr(params)}, ${e.b.pstr(params)})'
		}
		CaseExpressionCoalesce {
			'COALESCE(${e.exprs.map(it.pstr(params)).join(', ')})'
		}
	}
}

fn (e CaseExpression) compile(mut c Compiler) !CompileResult {
	match e {
		CaseWhen { return e.compile(mut c) }
		CaseExpressionNullIf {
			compiled_a := e.a.compile(mut c)!
			compiled_b := e.b.compile(mut c)!

			return CompileResult{
				run:          fn [compiled_a, compiled_b] (mut conn Connection, data Row, params map[string]Value) !Value {
					a := compiled_a.run(mut conn, data, params)!
					b := compiled_b.run(mut conn, data, params)!

					if a.typ.typ != b.typ.typ {
						return sqlstate_42804('in NULLIF', a.typ.str(), b.typ.str())
					}

					cmp := compare(a, b)!
					if cmp == .is_equal {
						return new_null_value(a.typ.typ)
					}

					return a
				}
				typ:          compiled_a.typ
				contains_agg: compiled_a.contains_agg || compiled_b.contains_agg
			}
		}
		CaseExpressionCoalesce {
			compiled_exprs := e.exprs.map(it.compile(mut c)!)
			if c.conn.pg_identifiers && compiled_exprs.all(it.typ.typ.is_number()) {
				mut target := compiled_exprs[0].typ
				for arg in compiled_exprs[1..] {
					target = set_column_type(.union_rows, target, arg.typ, false, false)!
				}
				return CompileResult{
					run: fn [compiled_exprs, target] (mut conn Connection, data Row, params map[string]Value) !Value {
						for arg in compiled_exprs {
							value := arg.run(mut conn, data, params)!
							if !value.is_null {
								return cast(mut conn, 'COALESCE', value, target)
							}
						}
						return new_null_value(target.typ)
					}
					typ: target
					contains_agg: compiled_exprs.any(it.contains_agg)
				}
			}

			mut contains_agg := false
			for _, compiled_expr in compiled_exprs {
				contains_agg = contains_agg || compiled_expr.contains_agg
			}

			return CompileResult{
				run:          fn [compiled_exprs] (mut conn Connection, data Row, params map[string]Value) !Value {
					mut typ := SQLType.is_varchar
					mut first := true
					for i, compiled_expr in compiled_exprs {
						typ2 := compiled_expr.typ

						if first {
							typ = typ2.typ
							first = false
						} else if typ != typ2.typ {
							return sqlstate_42804('in argument ${i + 1} of COALESCE',
								typ.str(), typ2.typ.str())
						}
					}

					mut value := Value{}
					for compiled_expr in compiled_exprs {
						value = compiled_expr.run(mut conn, data, params)!

						if !value.is_null {
							return value
						}
					}

					return new_null_value(value.typ.typ)
				}
				typ:          compiled_exprs[0].typ
				contains_agg: contains_agg
			}
		}
	}
}

struct CaseExpressionNullIf {
	a &ValueExpression
	b &ValueExpression
}

struct CaseExpressionCoalesce {
	exprs []ValueExpression
}

struct CaseArm {
	when   ValueExpression
	result CastOperand
}

struct CaseWhen {
	operand   ?&ValueExpression
	arms      []CaseArm
	otherwise &CastOperand
}

fn (e CaseWhen) pstr(params map[string]Value) string {
	mut sql := 'CASE'
	if operand := e.operand {
		sql += ' ${operand.pstr(params)}'
	}
	for arm in e.arms {
		sql += ' WHEN ${arm.when.pstr(params)} THEN ${arm.result.pstr(params)}'
	}
	return sql + ' ELSE ${e.otherwise.pstr(params)} END'
}

fn (e CaseWhen) compile(mut c Compiler) !CompileResult {
	operand := if value := e.operand {
		?CompileResult(value.compile(mut c)!)
	} else {
		none
	}
	mut conditions := []CompileResult{cap: e.arms.len}
	mut contains_agg := if value := operand { value.contains_agg } else { false }
	for arm in e.arms {
		condition := arm.when.compile(mut c)!
		if operand == none && condition.typ.typ != .is_boolean {
			return sqlstate_42804('in CASE WHEN', condition.typ.str(), 'BOOLEAN')
		}
		conditions << condition
		contains_agg = contains_agg || condition.contains_agg
	}

	mut results := []?CompileResult{cap: e.arms.len + 1}
	mut result_type := ?Type(none)
	mut expressions := e.arms.map(it.result)
	expressions << *e.otherwise
	for expr in expressions {
		if expr is NullSpecification {
			results << none
			continue
		}
		result := expr.compile(mut c)!
		inferred := if result.typ.uses_string() { new_type('VARCHAR', 0, 0) } else { result.typ }
		result_type = if previous := result_type {
			if previous.typ == inferred.typ {
				previous
			} else {
				most_specific_type(previous, inferred)!
			}
		} else {
			inferred
		}
		contains_agg = contains_agg || result.contains_agg
		results << result
	}
	typ := result_type or { new_type('VARCHAR', 0, 0) }

	return CompileResult{
		run:          fn [operand, conditions, results, typ] (mut conn Connection, data Row, params map[string]Value) !Value {
			value := if input := operand {
				input.run(mut conn, data, params)!
			} else {
				new_unknown_value()
			}
			mut selected := conditions.len
			for i, condition in conditions {
				test := condition.run(mut conn, data, params)!
				matched := if operand != none {
					compare(value, test)! == .is_equal
				} else {
					test.bool_value() == .is_true
				}
				if matched {
					selected = i
					break
				}
			}
			if result := results[selected] {
				return cast(mut conn, 'CASE result', result.run(mut conn, data, params)!, typ)
			}
			return new_null_value(typ.typ)
		}
		typ:          typ
		contains_agg: contains_agg
	}
}
