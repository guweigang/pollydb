module vsql

// ISO/IEC 9075-2:2016(E), 7.3, <table value constructor>
//
// Specify a set of <row value expression>s to be constructed into a table.

type SimpleTable = ParenthesizedQuery | QuerySpecification | SetQuery | []RowValueConstructor

fn (e SimpleTable) pstr(params map[string]Value) string {
	match e {
		QuerySpecification {
			return '<subquery>'
		}
		SetQuery {
			return '${e.left.pstr(params)} ${e.kind.label(e.all)} ${e.right.pstr(params)}'
		}
		ParenthesizedQuery {
			return '(${e.query.pstr(params)})'
		}
		[]RowValueConstructor {
			mut elements := []string{}
			for element in e {
				elements << element.pstr(params)
			}

			return 'VALUES ${elements.join(', ')}'
		}
	}
}

// A ValuesOperation provides a VALUES derived implicit table.
struct ValuesOperation {
	rows        []RowValueConstructor
	offset      Value
	correlation Correlation
	params      map[string]Value
	output      Columns
mut:
	conn &Connection
}

// TODO(elliotchance): It's important we return a pointer, otherwise there's
//  some weird memory issues where the rows can just disappear sometimes. I
//  suspect this is just immaturity with the garbage collector and the pointer
//  may be removed in the future. Run the test suite a few times and if it
//  passes you're in the clear.
fn new_values_operation(rows []RowValueConstructor, offset Value, correlation Correlation, mut conn Connection, params map[string]Value) !&ValuesOperation {
	first := rows.first()
	expressions := values_row_expressions(first)!
	for row in rows {
		width := values_row_expressions(row)!.len
		if width != expressions.len {
			return sqlstate_42601('VALUES rows must have the same number of columns')
		}
		if row is ExplicitRowValueConstructor && correlation.columns.len > 0
			&& width != correlation.columns.len {
			return sqlstate_42601('ROW provides the wrong number of columns for the correlation')
		}
	}

	mut compiler := Compiler{
		conn:   conn
		params: params
	}
	mut types := []Type{cap: expressions.len}
	for expr in expressions {
		types << expr.compile(mut compiler)!.typ
	}
	mut columns := []Column{}
	if correlation.columns.len > 0 {
		for i, name in correlation.columns {
			columns << Column{ name: name, typ: if types.len == 1 { types[0] } else { types[i] } }
		}
	} else {
		for i, typ in types {
			columns << Column{ name: Identifier{ sub_entity_name: 'COL${i + 1}' }, typ: typ }
		}
	}
	return &ValuesOperation{
		rows:        rows
		offset:      offset
		correlation: correlation
		params:      params
		conn:        conn
		output:      columns
	}
}

fn values_row_expressions(row RowValueConstructor) ![]ValueExpression {
	match row {
		ExplicitRowValueConstructor {
			expression := row as ExplicitRowValueConstructor
			match expression {
				ExplicitRowValueConstructorRow { return expression.exprs }
				QueryExpression { return sqlstate_42601('a VALUES row cannot be a subquery') }
			}
		}
		CommonValueExpression { return [ValueExpression(row)] }
		BooleanValueExpression { return [ValueExpression(row)] }
	}
}

fn (o &ValuesOperation) str() string {
	mut rows := []string{}
	for row in o.rows {
		rows << row.pstr(o.params)
	}

	return 'VALUES (${o.columns()}) = ${rows.join(', ')}'
}

fn (o &ValuesOperation) columns() Columns {
	return o.output
}

fn (mut o ValuesOperation) execute(_ []Row) ![]Row {
	mut c := Compiler{
		conn:   o.conn
		params: o.params
	}
	offset := int((o.offset.compile(mut c)!.run(mut o.conn, Row{}, o.params)!).f64_value())

	mut rows := []Row{}
	if offset >= o.rows.len {
		return rows
	}

	for row in o.rows[offset..] {
		rows << row.eval_row(mut o.conn, Row{
			data: map[string]Value{}
		}, o.params)!
	}

	columns := o.columns()
	if columns.len > 0 {
		for mut row in rows {
			mut data := map[string]Value{}
			for i in 1 .. row.data.len + 1 {
				name := columns[i - 1].name
				data[name.sub_entity_name] = row.data['COL${i}']
			}

			row = Row{
				data: data
			}
		}
	}

	return rows
}
