module vsql

// ISO/IEC 9075-2:2016(E), 7.13, <group by clause>
//
// Specify a grouped table derived by the application of the <group by clause>
// to the result of the previously specified clause.

struct GroupOperation {
	aggregates map[string]AggregateFunction
	// group_exprs contains the expressions for the GROUP BY itself, such as
	// "a".
	//
	// The SQL standard doesn't actually allow anything other than a identifer
	// to be used in GROUP BY expressions, but well keep them as []Identifier
	// because it's easier.
	group_exprs []Identifier

	params  map[string]Value
	tables  map[string]Table
	columns Columns
mut:
	conn &Connection
}

fn new_group_operation(aggregates map[string]AggregateFunction, group_exprs []Identifier, params map[string]Value, mut conn Connection, tables map[string]Table) !&GroupOperation {
	mut columns := []Column{}

	for expr in group_exprs {
		columns << expr.scoped_column(tables, conn)!
	}

	mut c := Compiler{
		conn:   conn
		params: params
		tables: tables
	}
	for key in aggregates.keys().sorted() {
		aggregate := aggregates[key] or { return error('missing aggregate: ${key}') }
		compiled := aggregate.compile(mut c)!
		columns << Column{Identifier{ custom_id: key, custom_typ: compiled.typ }, compiled.typ, false}
		if aggregate is RoutineInvocation {
			argument := aggregate.args[0].compile(mut c)!
			if argument.contains_agg {
				return sqlstate_42601('aggregate functions cannot be nested')
			}
		}
	}

	return &GroupOperation{
		aggregates:  aggregates
		group_exprs: group_exprs
		params:      params
		tables:      tables
		columns:     columns
		conn:        conn
	}
}

fn (o &GroupOperation) str() string {
	return 'GROUP BY (${o.columns()})'
}

fn (o &GroupOperation) columns() Columns {
	return o.columns
}

fn (mut o GroupOperation) execute(rows []Row) ![]Row {
	mut c := Compiler{
		conn:   o.conn
		params: o.params
		tables: o.tables
	}

	mut keys := []CompileResult{cap: o.group_exprs.len}
	for expr in o.group_exprs {
		keys << expr.compile(mut c)!
	}

	// The planner sorts rows by the grouping keys. Adjacent groups can share
	// the input row buffer instead of copying rows into separate arrays.
	mut starts := []int{}
	if rows.len > 0 || keys.len == 0 {
		starts << 0
	}
	for i in 1 .. rows.len {
		for key in keys {
			left := key.run(mut o.conn, rows[i - 1], o.params)!
			right := key.run(mut o.conn, rows[i], o.params)!
			if left.is_null && right.is_null {
				continue
			}
			if compare(left, right)! != .is_equal {
				starts << i
				break
			}
		}
	}

	mut final_rows := []Row{cap: starts.len}
	for start in starts {
		final_rows << (rows[start] or { Row{} })
	}
	starts << rows.len

	for key in o.aggregates.keys().sorted() {
		aggregate := o.aggregates[key] or { return error('missing aggregate: ${key}') }
		match aggregate {
			AggregateFunctionCount {
				for i, _ in final_rows {
					final_rows[i].data[key] = new_integer_value(starts[i + 1] - starts[i])
				}
			}
			RoutineInvocation {
				args := aggregate.args[0].compile(mut c)!
				func := o.conn.find_function(aggregate.function_name, [args.typ])!
				for i, _ in final_rows {
					set := rows[starts[i]..starts[i + 1]]
					mut values := []Value{cap: set.len}
					for row in set {
						values << args.run(mut o.conn, row, o.params)!
					}
					final_rows[i].data[key] = func.func(values)!
				}
			}
		}
	}

	return final_rows
}
