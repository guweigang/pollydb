module vsql

// ISO/IEC 9075-2:2016(E), 6.13, <cast specification>
//
// Specify a data conversion.

type CastOperand = NullSpecification | ValueExpression

fn (e CastOperand) pstr(params map[string]Value) string {
	return match e {
		ValueExpression, NullSpecification {
			e.pstr(params)
		}
	}
}

fn (e CastOperand) compile(mut c Compiler) !CompileResult {
	match e {
		ValueExpression, NullSpecification {
			return e.compile(mut c)!
		}
	}
}

struct CastSpecification {
	expr   &CastOperand
	target Type
}

fn postfix_cast(primary ValueExpressionPrimary, target Type) CastSpecification {
	expr := ValueExpression(CommonValueExpression(DatetimePrimary(primary)))
	return CastSpecification{ast_ref(CastOperand(expr)), target}
}

fn pg_cast_type(name string) !Type {
	return match name.to_upper().trim_string_left('PG_CATALOG.') {
		'OID' { pg_oid_type }
		'TEXT' { pg_text_type }
		'JSONB' { pg_jsonb_type }
		'INT2' { new_type('SMALLINT', 0, 0) }
		'INT4' { new_type('INTEGER', 0, 0) }
		'INT8' { new_type('BIGINT', 0, 0) }
		'BOOL' { new_type('BOOLEAN', 0, 0) }
		else { error_with_code('type does not exist: ${name}', sqlstate_to_int('42704')) }
	}
}

fn pg_array_type(element Type) !Type {
	if element.typ in [.is_varchar, .is_character] {
		return pg_text_array_type
	}
	return error_with_code('unsupported array type: ${element}[]', sqlstate_to_int('0A000'))
}

fn (e CastSpecification) pstr(params map[string]Value) string {
	return 'CAST(${e.expr.pstr(params)} AS ${e.target})'
}

fn (e CastSpecification) compile(mut c Compiler) !CompileResult {
	operand := *e.expr
	compiled_expr := if operand is NullSpecification {
		mut scoped := Compiler{ ...c, null_type: e.target }
		operand.compile(mut scoped)!
	} else {
		operand.compile(mut c)!
	}
	c.conn.hint_pg_parameter_type(compiled_expr.parameter_name, e.target)!

	return CompileResult{
		run:          fn [e, compiled_expr] (mut conn Connection, data Row, params map[string]Value) !Value {
			value := compiled_expr.run(mut conn, data, params)!

			return cast(mut conn, 'for CAST', value, e.target)!
		}
		typ:          e.target
		contains_agg: compiled_expr.contains_agg
	}
}
