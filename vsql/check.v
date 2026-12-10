module vsql

import time

// A CHECK is a row expression evaluated with the built-in SQL operators and
// functions. Its scope includes only the owning table.
pub struct RowProgram {
	conn   &Connection
	code   CompileResult
	fields Columns
}

pub fn (program RowProgram) column_names() []string {
	return program.fields.map(it.name.sub_entity_name)
}

pub fn (program RowProgram) evaluate(values map[string]Value) !Value {
	mut conn := *program.conn
	return program.run(mut conn, values)
}

pub fn (program RowProgram) evaluate_at(values map[string]Value, clock time.Time, offset i16) !Value {
	mut conn := *program.conn
	conn.sql_clock = fn [clock, offset] () (time.Time, i16) {
		return clock, offset
	}
	return program.run(mut conn, values)
}

fn (program RowProgram) run(mut conn Connection, values map[string]Value) !Value {
	mut data := map[string]Value{}
	for column in program.fields {
		name := column.name.sub_entity_name
		data[column.name.id()] = values[name] or { return sqlstate_42703(name) }
	}
	return program.code.run(mut conn, Row{ data: data }, map[string]Value{})
}

pub fn (program RowProgram) accepts(values map[string]Value) !bool {
	value := program.evaluate(values)!
	return value.is_null || value.bool_value() != .is_false
}

pub fn compile_check(source string, table Table, pg_identifiers ...bool) !RowProgram {
	program := compile_row_expression(source, table, ...pg_identifiers)!
	if program.code.typ.typ != .is_boolean {
		return sqlstate_42601('CHECK requires a Boolean expression')
	}
	return program
}

pub fn compile_row_expression(source string, table Table, pg_identifiers ...bool) !RowProgram {
	pg := pg_identifiers.len > 0 && pg_identifiers[0]
	tokens, _ := tokenize_sql('VALUES ROW(${source})', false, pg)!
	mut lexer := Lexer{if pg { pg_identifier_tokens(tokens)! } else { tokens }, 0}
	mut parser := yy_new_parser()
	parser.parse(mut lexer)!
	stmt := (parser as YYParserImpl).lval.v as Stmt
	if stmt !is QueryExpression {
		return sqlstate_42601('expected one row expression')
	}
	body := stmt.body
	rows := match body {
		[]RowValueConstructor { body }
		else { return sqlstate_42601('expected one row expression') }
	}
	if rows.len != 1 {
		return sqlstate_42601('expected one row expression')
	}
	exprs := values_row_expressions(rows[0])!
	if exprs.len != 1 {
		return sqlstate_42601('expected one row expression')
	}
	mut conn := &Connection{ strict_column_scope: true, sql_clock: default_now, pg_identifiers: pg }
	register_builtin_funcs(mut conn)!
	register_operators(mut conn)
	mut compiler := Compiler{
		conn:             conn
		tables:           {
			table.name.id(): table
		}
		params:           map[string]Value{}
		check_expression: true
	}
	code := exprs[0].compile(mut compiler)!
	if code.contains_agg {
		return sqlstate_42601('expected a scalar row expression')
	}
	return RowProgram{
		conn:   conn
		code:   code
		fields: table.columns.filter(it.name.sub_entity_name in compiler.check_columns)
	}
}

// Cast with the clock and zone captured by the schema change.
pub fn cast_schema_value(value Value, target Type, clock time.Time, offset i16) !Value {
	mut conn := &Connection{
		sql_clock: fn [clock, offset] () (time.Time, i16) {
			return clock, offset
		}
	}
	return cast(mut conn, 'column type change', value, target)
}
