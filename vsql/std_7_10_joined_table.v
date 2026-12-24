module vsql

// ISO/IEC 9075-2:2016(E), 7.10, <joined table>
//
// Specify a table derived from a Cartesian product, inner join, or outer join.

struct JoinOperation {
	left_columns  Columns
	join_type     string
	right_columns Columns
	specification ?BooleanValueExpression
	params        map[string]Value
	tables        map[string]Table
mut:
	conn &Connection
	plan Plan
}

fn new_join_operation(left_columns Columns, join_type string, right_columns Columns, specification ?BooleanValueExpression, params map[string]Value, conn &Connection, plan Plan, tables map[string]Table) &JoinOperation {
	return &JoinOperation{left_columns, join_type, right_columns, specification, params, tables, conn, plan}
}

fn (o &JoinOperation) str() string {
	if predicate := o.specification {
		return '${o.join_type} JOIN ON ${predicate.pstr(map[string]Value{})} (${o.columns()})'
	}
	return 'CROSS JOIN (${o.columns()})'
}

fn (o &JoinOperation) columns() Columns {
	mut columns := o.left_columns
	columns << o.right_columns

	return columns
}

fn (mut o JoinOperation) execute(_ []Row) ![]Row {
	mut left_plan := o.plan.subplans['\$1'] or { return error('missing join left subplan') }
	mut right_plan := o.plan.subplans['\$2'] or { return error('missing join right subplan') }
	left_rows := left_plan.execute([]Row{})!
	right_rows := right_plan.execute([]Row{})!
	mut compiler := Compiler{ conn: o.conn, params: o.params, tables: o.tables }
	predicate := if expression := o.specification {
		?CompileResult(expression.compile(mut compiler)!)
	} else {
		?CompileResult(none)
	}
	if o.join_type == 'RIGHT' {
		return o.join_rows(right_rows, left_rows, o.left_columns, true, true, false, predicate)
	}
	return o.join_rows(left_rows, right_rows, o.right_columns, false,
		o.join_type in ['LEFT', 'FULL'], o.join_type == 'FULL', predicate)
}

fn (mut o JoinOperation) join_rows(outer []Row, inner []Row, inner_columns Columns, swapped bool, preserve_outer bool, preserve_inner bool, predicate ?CompileResult) ![]Row {
	mut matches := []Row{}
	mut matched_inner := []bool{len: if preserve_inner { inner.len } else { 0 }}
	empty_inner := null_join_row(inner_columns)
	for outer_row in outer {
		mut matched := false
		for i, inner_row in inner {
			row := merge_join_rows(outer_row, inner_row, swapped)
			if condition := predicate {
				if !is_true_predicate(condition.run(mut o.conn, row, o.params)!)! {
					continue
				}
			}
			matches << row
			matched = true
			if preserve_inner {
				matched_inner[i] = true
			}
		}
		if preserve_outer && !matched {
			matches << merge_join_rows(outer_row, empty_inner, swapped)
		}
	}
	if preserve_inner {
		empty_outer := null_join_row(o.left_columns)
		for i, row in inner {
			if !matched_inner[i] {
				matches << merge_join_rows(empty_outer, row, false)
			}
		}
	}
	return matches
}

fn null_join_row(columns Columns) Row {
	mut data := map[string]Value{}
	for column in columns {
		data[column.name.id()] = new_null_value(column.typ.typ)
	}
	return new_row(data)
}

fn merge_join_rows(outer Row, inner Row, swapped bool) Row {
	left, right := if swapped { inner, outer } else { outer, inner }
	mut data := left.data.clone()
	for name, value in right.data {
		data[name] = value
	}
	return new_row(data)
}
