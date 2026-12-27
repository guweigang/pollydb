module vsql

// ISO/IEC 9075-2:2016(E), 10.4, <routine invocation>
//
// Invoke an SQL-invoked routine.

struct RoutineInvocation {
	function_name string
	args          []ValueExpression
}

fn reference_call(table Identifier, key ValueExpression, cid ValueExpression) RoutineInvocation {
	literal := ValueSpecification(new_varchar_value(table.str()))
	name := ValueExpression(CommonValueExpression(DatetimePrimary(ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(literal)))))
	return RoutineInvocation{'POLLY_MAKE_REF', [name, key, cid]}
}

fn (e RoutineInvocation) pstr(params map[string]Value) string {
	args := e.args.map(it.pstr(params)).join(', ')
	return '${e.function_name}(${args})'
}

fn (e RoutineInvocation) compile(mut c Compiler) !CompileResult {
	mut compiled_args := []CompileResult{cap: e.args.len}
	mut arg_types := []Type{cap: e.args.len}
	for arg in e.args {
		compiled := arg.compile(mut c)!
		compiled_args << compiled
		arg_types << compiled.typ
	}

	func_name := e.function_name

	// Allow untyped parameters or unknown PG string literals to match JSONB functions.
	mut lookup_types := arg_types.clone()
	if func_name in ['JSONB_TYPEOF', 'PG_CATALOG.JSONB_TYPEOF'] && lookup_types.len == 1 {
		if compiled_args[0].pg_unknown_text != none || c.conn.pg_parameter_unresolved(compiled_args[0].parameter_name) {
			lookup_types[0] = pg_jsonb_type
		}
	} else if func_name in ['JSONB_SET', 'PG_CATALOG.JSONB_SET'] && lookup_types.len in [3, 4] {
		if compiled_args[0].pg_unknown_text != none || c.conn.pg_parameter_unresolved(compiled_args[0].parameter_name) {
			lookup_types[0] = pg_jsonb_type
		}
		if compiled_args[1].pg_unknown_text != none || c.conn.pg_parameter_unresolved(compiled_args[1].parameter_name) {
			lookup_types[1] = pg_text_array_type
		}
		if compiled_args[2].pg_unknown_text != none || c.conn.pg_parameter_unresolved(compiled_args[2].parameter_name) {
			lookup_types[2] = pg_jsonb_type
		}
		if lookup_types.len == 4 && (compiled_args[3].pg_unknown_text != none || c.conn.pg_parameter_unresolved(compiled_args[3].parameter_name)) {
			lookup_types[3] = new_type('BOOLEAN', 0, 0)
		}
	}

	found_func := c.conn.find_function(func_name, lookup_types)!

	if found_func.is_agg {
		if c.check_expression {
			return sqlstate_42601('CHECK does not allow aggregates')
		}
		if e.args.len != 1 {
			return sqlstate_42601('aggregate function ${func_name} requires one argument')
		}
		key := e.pstr(c.params)
		c.aggregates[key] = AggregateFunction(e)
		return Identifier{
			custom_id:  key
			custom_typ: found_func.return_type
		}.compile(mut c)!.with_agg(true)
	}

	if e.args.len != found_func.arg_types.len {
		return sqlstate_42883('${func_name} has ${e.args.len} ${pluralize(e.args.len, 'argument')} but needs ${found_func.arg_types.len} ${pluralize(found_func.arg_types.len, 'argument')}')
	}

	for i, target_typ in found_func.arg_types {
		c.conn.hint_pg_parameter_type(compiled_args[i].parameter_name, target_typ)!
	}

	target_types := found_func.arg_types.clone()
	return CompileResult{
		run:          fn [found_func, func_name, target_types, compiled_args] (mut conn Connection, data Row, params map[string]Value) !Value {
			mut args := []Value{cap: target_types.len}
			for i, typ in target_types {
				arg := compiled_args[i].run(mut conn, data, params)!
				// A character expression already has its padding. A literal's
				// inferred size is its byte length and must not pad its value.
				if typ.typ == .is_character && arg.typ.typ == .is_character {
					args << arg
				} else if typ.typ == .is_varchar && arg.typ.typ in [.is_varchar, .is_character] {
					args << arg
				} else {
					args << cast(mut conn, 'argument ${i + 1} in ${func_name}', arg, typ)!
				}
			}

			return found_func.func(args)!
		}
		typ:          found_func.return_type
		contains_agg: compiled_args.any(it.contains_agg)
	}
}

fn (e RoutineInvocation) resolve_identifiers(conn &Connection, tables map[string]Table) !RoutineInvocation {
	return RoutineInvocation{e.function_name, e.args}
}
