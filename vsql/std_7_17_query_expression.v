module vsql

import strconv
import time

// ISO/IEC 9075-2:2016(E), 7.17, <query expression>
//
// Specify a table.

struct QueryExpression {
	body   SimpleTable
	common []CommonTableExpression
	fetch  ?ValueExpression
	offset ?ValueExpression
	order  []SortSpecification
	lock   RowLockClause
}

fn (e QueryExpression) has_modifying_cte() bool {
	return e.common.any(it.write_stmt != none)
}

fn (e QueryExpression) pstr(params map[string]Value) string {
	return '<subquery>'
}

fn (stmt QueryExpression) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()

	mut attempts := 0
	for {
		mut plan := create_plan(stmt, params, mut conn)!
		rows := plan.execute([]Row{}) or {
			if err.code() == row_lock_retry_code {
				mut catalog := conn.catalog()
				can_refresh := stmt.lock.mode != .none
					&& conn.tx_isolation in [.read_committed, .read_uncommitted]
					&& !catalog.transaction_writes
					&& attempts < 32
				if can_refresh {
					if mut backend := catalog.backend {
						if mut backend is RowLockingBackend {
							if backend.refresh_read_committed_snapshot()! {
								attempts++
								continue
							}
						}
					}
				}
				return sqlstate_40001('could not serialize access due to concurrent update')
			}
			return err
		}
		return new_result(plan.columns(), rows, elapsed_parse, t.elapsed())
	}
	return sqlstate_40001('could not serialize access due to concurrent update')
}

fn (stmt QueryExpression) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	mut plan := create_plan(stmt, params, mut conn)!

	return plan.explain(elapsed_parse)
}

struct OrderOperation {
	order   []SortSpecification
	params  map[string]Value
	columns Columns
	tables  map[string]Table
mut:
	conn &Connection
}

fn new_order_operation(order []SortSpecification, params map[string]Value, conn &Connection, columns Columns, tables map[string]Table) &OrderOperation {
	return &OrderOperation{order, params, columns, tables, conn}
}

fn (o &OrderOperation) str() string {
	mut specs := []string{}
	for spec in o.order {
		specs << spec.pstr(o.params)
	}

	return 'ORDER BY ${specs.join(', ')}'
}

fn (o &OrderOperation) columns() Columns {
	// Ordering doesn't change the columns so just pass through from the last
	// operation.
	return o.columns
}

fn (mut o OrderOperation) execute(rows []Row) ![]Row {
	return o.sorted(rows, none, 0, max_i64)
}

fn compare_order_keys(a OrderedRow, b OrderedRow, specs []SortSpecification) !int {
	// ISO/IEC 9075-2:2016(E), 10.10, <sort specification list>:
	//
	// General Rules
	//
	// 1) A <sort specification list> defines an ordering of rows, as follows:
	//
	//    a) Let N be the number of <sort specification>s.
	//
	//    b) Let Ki, 1 (one) ≤ i ≤ N, be the <sort key> contained in the i-th
	//       <sort specification>.
	//
	//    c) Each <sort specification> specifies the sort direction for the
	//       corresponding sort key Ki. If DESC is not specified in the i-th
	//       <sort specification>, then the sort direction for Ki is ascending and
	//       the applicable <comp op> is the <less than operator>. Otherwise, the
	//       sort direction for Ki is descending and the applicable <comp op> is
	//       the <greater than operator>.
	//
	//    d) Let P be any row of the collection of rows to be ordered, and let Q
	//       be any other row of the same collection of rows.
	//
	//    e) Let PVi and QVi be the values of Ki in P and Q, respectively. The
	//       relative position of rows P and Q in the result is determined by
	//       comparing PVi and QVi as follows:
	//
	//       i) The comparison is performed according to the General Rules of
	//
	//          Case:
	//
	//          1) If the declared type of Ki is a row type, then this Subclause,
	//             applied recursively.
	//          2) Otherwise, Subclause 8.2, “<comparison predicate>”, where the
	//             <comp op> is the applicable <comp op> for Ki.
	//
	//       ii) The comparison is performed with the following special treatment
	//           of null values.
	//
	//           Case:
	//
	//           1) If PVi and QVi are both the null value, then they are
	//              considered equal to each other.
	//           2) If PVi is the null value and QVi is not the null value, then
	//
	//              Case:
	//
	//              A) If NULLS FIRST is specified or implied, then PVi <comp op>
	//                 QVi is considered to be True.
	//              B) If NULLS LAST is specified or implied, then PVi <comp op>
	//                 QVi is considered to be False.
	//
	//           3) If PVi is not the null value and QVi is the null value, then
	//
	//              Case:
	//
	//              A) If NULLS FIRST is specified or implied, then PVi <comp op>
	//                 QVi is considered to be False.
	//              B) If NULLS LAST is specified or implied, then PVi <comp op>
	//                 QVi is considered to be True.
	//
	//    f) PVi is said to precede QVi if the value of the <comparison predicate>
	//       “PVi <comp op> QVi” is True for the applicable <comp op>.
	//
	//    g) If PVi and QVi are not the null value and the result of
	//       “PVi <comp op> QVi” is Unknown, then the relative ordering of PVi and
	//       QVi is implementation-dependent.
	//
	//    h) The relative position of row P is before row Q if PVn precedes QVn
	//       for some n, 1 (one) ≤ n ≤ N, and PVi is not distinct from QVi for all
	//       i < n.
	//
	//    i) Two rows that are not distinct with respect to the
	//       <sort specification>s are said to be peers of each other. The
	//       relative ordering of peers is implementation-dependent.
	for i, spec in specs {
		left := a.keys[i]
		right := b.keys[i]

		if left.is_null && right.is_null {
			continue
		}

		if left.is_null || right.is_null {
			nulls_first := spec.nulls_first()
			return if left.is_null == nulls_first { -1 } else { 1 }
		}

		cmp := if spec.nulls_last_ascending && left.typ.typ == .is_varchar && right.typ.typ == .is_varchar {
			x, y := left.string_value(), right.string_value()
			if x < y { CompareResult.is_less } else if x > y { CompareResult.is_greater } else { CompareResult.is_equal }
		} else {
			compare(left, right)!
		}
		if cmp == .is_equal {
			continue
		}

		if cmp == .is_less {
			return if spec.is_asc { -1 } else { 1 }
		}

		return if spec.is_asc { 1 } else { -1 }
	}

	// Retain input order for peers even at the cutoff.
	return if a.position < b.position { -1 } else if a.position > b.position { 1 } else { 0 }
}

// A LimitOperation stops after a specified number of rows have been received.
// It is also used for OFFSET clauses.
struct LimitOperation {
	fetch   ?ValueExpression
	offset  ?ValueExpression
	params  map[string]Value
	columns Columns
mut:
	conn &Connection
}

fn new_limit_operation(fetch ?ValueExpression, offset ?ValueExpression, params map[string]Value, mut conn Connection, columns Columns) &LimitOperation {
	return &LimitOperation{fetch, offset, params, columns, conn}
}

fn (o &LimitOperation) str() string {
	mut s := ''

	if offset := o.offset {
		s = 'OFFSET ${offset.pstr(o.params)} ROWS'
	}

	if fetch := o.fetch {
		s += ' FETCH FIRST ${fetch.pstr(o.params)} ROWS ONLY'
	}

	return s.trim_space()
}

fn (o &LimitOperation) columns() Columns {
	// Limit doesn't change the columns so just pass through from the last
	// operation.
	return o.columns
}

fn pagination_integer(value Value, clause string) !i64 {
	if value.typ.typ in [.is_smallint, .is_integer, .is_bigint] {
		return value.int_value()
	}
	// Existing embedded callers can supply numeric host variables for OFFSET/FETCH.
	if value.typ.typ in [.is_real, .is_double_precision, .is_numeric] {
		return value.as_int()
	}
	if value.typ.typ == .is_character {
		return strconv.parse_int(value.string_value().trim_space(), 10, 64) or {
			return error_with_code('invalid integer for ${clause}', sqlstate_to_int('22P02'))
		}
	}
	return error_with_code('${clause} requires an integer', sqlstate_to_int('42804'))
}

fn (mut o LimitOperation) bounds() !(i64, ?i64) {
	mut c := Compiler{
		conn:   o.conn
		params: o.params
	}
	mut offset := i64(0)
	if off := o.offset {
		value := off.compile(mut c)!.run(mut o.conn, Row{}, o.params)!
		offset = if value.is_null { i64(0) } else { pagination_integer(value, 'OFFSET')! }
		if offset < 0 {
			return error_with_code('OFFSET must not be negative', sqlstate_to_int('2201X'))
		}
	}
	if fetch := o.fetch {
		value := fetch.compile(mut c)!.run(mut o.conn, Row{}, o.params)!
		if value.is_null {
			return offset, none
		}
		count := pagination_integer(value, 'LIMIT')!
		if count < 0 {
			return error_with_code('LIMIT must not be negative', sqlstate_to_int('2201W'))
		}
		return offset, count
	}
	return offset, none
}

fn (mut o LimitOperation) execute(rows []Row) ![]Row {
	offset, fetch := o.bounds()!
	if offset >= rows.len {
		return []Row{}
	}
	available := i64(rows.len) - offset
	count := fetch or { available }
	end := if count < available { offset + count } else { i64(rows.len) }
	return rows[offset..end]
}
