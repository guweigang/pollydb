module vsql

struct WindowSpecification {
	partition []ValueExpression
	order     []SortSpecification
}

struct WindowFunction {
	kind string
	spec WindowSpecification
}

fn (expression WindowFunction) pstr(params map[string]Value) string {
	mut clauses := []string{}
	if expression.spec.partition.len > 0 {
		clauses << 'PARTITION BY ${expression.spec.partition.map(it.pstr(params)).join(', ')}'
	}
	if expression.spec.order.len > 0 {
		clauses << 'ORDER BY ${expression.spec.order.map(it.pstr(params)).join(', ')}'
	}
	return '${expression.kind}() OVER (${clauses.join(' ')})'
}

fn (expression WindowFunction) compile(mut compiler Compiler) !CompileResult {
	if compiler.check_expression {
		return sqlstate_42601('stored row expressions cannot use windows')
	}
	key := expression.pstr(compiler.params)
	compiler.windows[key] = expression
	return Identifier{
		custom_id:  key
		custom_typ: new_type('BIGINT', 0, 0)
	}.compile(mut compiler)
}

struct WindowOperation {
	keys       []string
	windows    map[string]WindowFunction
	params     map[string]Value
	tables     map[string]Table
	in_columns Columns
mut:
	conn &Connection
}

fn add_window_plan(mut plan Plan, stmt QueryExpression, params map[string]Value, mut conn Connection, tables map[string]Table) ! {
	mut compiler := Compiler{ conn: conn, params: params, tables: tables }
	if stmt.body is QuerySpecification {
		expressions := stmt.body.exprs
		if expressions is []DerivedColumn {
			for expression in expressions {
				_ = expression.expr.compile(mut compiler)!
			}
		}
	}
	for order in stmt.order {
		_ = order.expr.compile(mut compiler) or { continue }
	}
	if compiler.windows.len > 0 {
		plan.operations << WindowOperation{
			keys:       compiler.windows.keys().sorted()
			windows:    compiler.windows
			params:     params
			tables:     tables
			in_columns: plan.columns()
			conn:       conn
		}
	}
}

fn (operation WindowOperation) str() string {
	return 'WINDOW (${operation.keys.join(', ')})'
}

fn (operation WindowOperation) columns() Columns {
	return operation.in_columns
}

fn (mut operation WindowOperation) execute(rows []Row) ![]Row {
	mut result := rows.clone()
	for mut row in result {
		row.data = row.data.clone()
	}
	for key in operation.keys {
		window := operation.windows[key]
		mut compiler := Compiler{ conn: operation.conn, params: operation.params, tables: operation.tables }
		partitions := window.spec.partition.map(it.compile(mut compiler)!)
		ordering := window.spec.order.map(it.expr.compile(mut compiler)!)
		if compiler.windows.len > 0 {
			return sqlstate_42601('window functions cannot be nested')
		}
		mut positions := []WindowPosition{cap: rows.len}
		for i, row in rows {
			positions << WindowPosition{
				index:     i
				partition: partitions.map(it.run(mut operation.conn, row, operation.params)!)
				order:     ordering.map(it.run(mut operation.conn, row, operation.params)!)
			}
		}
		ascending := window.spec.order.map(it.is_asc)
		sorted := sort_window_positions(positions, ascending)!
		mut first := 0
		mut rank := i64(1)
		mut dense := i64(1)
		for i, point in sorted {
			if i > 0 {
				previous := sorted[i - 1]
				if compare_window_keys(point.partition, previous.partition, []bool{})! != 0 {
					first = i
					rank = 1
					dense = 1
				} else if compare_window_keys(point.order, previous.order, ascending)! != 0 {
					rank = i64(i - first + 1)
					dense++
				}
			}
			number := match window.kind {
				'RANK' { rank }
				'DENSE_RANK' { dense }
				else { i64(i - first + 1) }
			}
			result[point.index].data[key] = new_bigint_value(number)
		}
	}
	return result
}

struct WindowPosition {
	index     int
	partition []Value
	order     []Value
}

fn compare_window_keys(left []Value, right []Value, ascending []bool) !int {
	for i, a in left {
		b := right[i]
		if a.is_null && b.is_null {
			continue
		}
		direction := if i < ascending.len && !ascending[i] { -1 } else { 1 }
		if a.is_null {
			return direction
		}
		if b.is_null {
			return -direction
		}
		match compare(a, b)! {
			.is_less { return -direction }
			.is_greater { return direction }
			.is_equal, .is_unknown {}
		}
	}
	return 0
}

fn sort_window_positions(rows []WindowPosition, ascending []bool) ![]WindowPosition {
	if rows.len < 2 {
		return rows
	}
	mid := rows.len / 2
	left := sort_window_positions(rows[..mid], ascending)!
	right := sort_window_positions(rows[mid..], ascending)!
	mut result := []WindowPosition{cap: rows.len}
	mut i := 0
	mut j := 0
	for i < left.len && j < right.len {
		a := left[i]
		b := right[j]
		partition := compare_window_keys(a.partition, b.partition, []bool{})!
		order := if partition == 0 {
			compare_window_keys(a.order, b.order, ascending)!
		} else {
			partition
		}
		if order <= 0 {
			result << a
			i++
		} else {
			result << b
			j++
		}
	}
	result << left[i..]
	result << right[j..]
	return result
}
