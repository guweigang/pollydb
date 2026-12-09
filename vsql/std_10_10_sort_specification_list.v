module vsql

// ISO/IEC 9075-2:2016(E), 10.10, <sort specification list>
//
// Specify a sort order.

struct SortSpecification {
	expr                 ValueExpression
	is_asc               bool
	nulls_last_ascending bool
	null_order           NullOrder
	bound_expr           ?&ValueExpression
}

fn (e SortSpecification) key_expr() ValueExpression {
	if bound := e.bound_expr {
		return *bound
	}
	return e.expr
}

enum NullOrder {
	default_order
	first
	last
}

fn (e SortSpecification) pstr(params map[string]Value) string {
	direction := if e.is_asc { 'ASC' } else { 'DESC' }
	nulls := match e.null_order {
		.first { ' NULLS FIRST' }
		.last { ' NULLS LAST' }
		.default_order { '' }
	}
	return '${e.expr.pstr(params)} ${direction}${nulls}'
}
