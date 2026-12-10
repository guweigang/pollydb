module vsql

import math
import strings

enum SetKind {
	union_rows
	intersect
	except
}

fn (kind SetKind) label(all bool) string {
	name := match kind {
		.union_rows { 'UNION' }
		.intersect { 'INTERSECT' }
		.except { 'EXCEPT' }
	}
	return if all { name + ' ALL' } else { name }
}

struct ParenthesizedQuery {
	query &QueryExpression
}

struct SetQuery {
	left  &SimpleTable
	right &SimpleTable
	kind  SetKind
	all   bool
}

fn set_query(left SimpleTable, right SimpleTable, kind SetKind, all bool) SimpleTable {
	return SimpleTable(SetQuery{left: ast_ref(left), right: ast_ref(right), kind: kind, all: all})
}

struct SetOperation {
	output Columns
	kind   SetKind
	all    bool
mut:
	left  Plan
	right Plan
	conn  &Connection
}

fn create_set_plan(set SetQuery, params map[string]Value, mut conn Connection) !(Plan, map[string]Table) {
	left := create_query_expression_plan(QueryExpression{ body: *set.left }, params, mut conn, Correlation{})!
	right := create_query_expression_plan(QueryExpression{ body: *set.right }, params, mut conn, Correlation{})!
	left_columns, right_columns := left.columns(), right.columns()
	if left_columns.len != right_columns.len {
		return sqlstate_42601('each ${set.kind.label(set.all)} query must have the same number of columns')
	}
	require_unique_output_names(left_columns)!
	require_unique_output_names(right_columns)!
	mut columns := []Column{cap: left_columns.len}
	for i, column in left_columns {
		left_type, left_unknown := set_input_type(left, i, column.typ, set.kind)!
		right_type, right_unknown := set_input_type(right, i, right_columns[i].typ, set.kind)!
		columns << Column{
			name: Identifier{ sub_entity_name: column.name.sub_entity_name }
			typ:  set_column_type(set.kind, left_type, right_type, left_unknown, right_unknown)!
		}
	}
	mut plan := Plan{}
	plan.operations << SetOperation{
		output: columns
		kind:   set.kind
		all:    set.all
		left:   left
		right:  right
		conn:   conn
	}
	return plan, map[string]Table{}
}

fn require_unique_output_names(columns Columns) ! {
	mut seen := map[string]bool{}
	for column in columns {
		name := column.name.sub_entity_name
		if name in seen {
			return error_with_code('this query requires distinct output column names: ${name}',
				sqlstate_to_int('0A000'))
		}
		seen[name] = true
	}
}

fn set_input_type(plan Plan, index int, typ Type, kind SetKind) !(Type, bool) {
	for operation in plan.operations {
		if operation is ExprOperation && index < operation.exprs.len {
			return set_expression_type(operation.exprs[index].expr, typ)
		}
		if operation is ValuesOperation {
			mut compiler := Compiler{ conn: operation.conn, params: operation.params }
			mut common := typ
			mut unresolved := true
			for row in operation.rows {
				expressions := values_row_expressions(row)!
				expression := expressions[index]
				value_type, unknown := set_expression_type(expression, expression.compile(mut compiler)!.typ)
				if !unknown {
					common = if unresolved {
						value_type
					} else {
						set_column_type(kind, common, value_type, false, false)!
					}
					unresolved = false
				}
			}
			return common, unresolved
		}
	}
	return typ, false
}

fn set_expression_type(expr ValueExpression, typ Type) (Type, bool) {
	if primary := scan_value_primary(expr) {
		if primary is ValueSpecification {
			if primary is Value {
				if primary.typ.typ == .is_smallint && !primary.is_null {
					return Type{ typ: .is_integer }, false
				}
				return typ, primary.is_null || primary.typ.typ == .is_character
			}
		}
	}
	return typ, false
}

fn set_column_type(kind SetKind, left Type, right Type, left_unknown bool, right_unknown bool) !Type {
	if left_unknown && right_unknown {
		return Type{ typ: .is_varchar, pg_oid: 25 }
	}
	if left_unknown {
		return Type{ ...right, not_null: false }
	}
	if right_unknown {
		return Type{ ...left, not_null: false }
	}
	if left.typ == right.typ && left.size == right.size && left.scale == right.scale
		&& left.pg_oid == right.pg_oid {
		return Type{ ...left, not_null: false }
	}
	if left.uses_string() && right.uses_string() {
		return Type{
			typ:    .is_varchar
			pg_oid: if left.pg_oid == 25 || right.pg_oid == 25 {
				25
			} else {
				0
			}
		}
	}
	if left.typ.is_number() && right.typ.is_number() {
		for typ in [SQLType.is_double_precision, .is_real, .is_numeric, .is_bigint, .is_integer,
			.is_smallint] {
			if left.typ == typ || right.typ == typ || (typ == .is_numeric
				&& (left.typ == .is_decimal || right.typ == .is_decimal)) {
				return Type{ typ: typ }
			}
		}
	}
	if left.typ == right.typ {
		return Type{
			typ:  left.typ
			size: if left.size > right.size {
				left.size
			} else {
				right.size
			}
		}
	}
	date_types := [SQLType.is_date, .is_timestamp_without_time_zone, .is_timestamp_with_time_zone]
	if left.typ in date_types && right.typ in date_types {
		return Type{
			typ:  if left.typ == .is_timestamp_with_time_zone || right.typ == .is_timestamp_with_time_zone {
				.is_timestamp_with_time_zone
			} else {
				.is_timestamp_without_time_zone
			}
			size: if left.size > right.size { left.size } else { right.size }
		}
	}
	return error_with_code('${kind.label(false)} types ${left} and ${right} cannot be matched',
		sqlstate_to_int('42804'))
}

fn (o SetOperation) str() string {
	return o.kind.label(o.all)
}

fn (o SetOperation) columns() Columns {
	return o.output
}

fn (mut o SetOperation) execute(_ []Row) ![]Row {
	operation := o.kind.label(o.all)
	mut left := coerce_set_rows(mut o.left, o.output, operation, mut o.conn)!
	right := coerce_set_rows(mut o.right, o.output, operation, mut o.conn)!
	names := o.output.map(it.name.id())
	if o.kind == .union_rows {
		left << right
		return if o.all { left } else { distinct_set_rows(left, names)! }
	}

	mut remaining := map[string]int{}
	for row in right {
		key := distinct_row_key(row, names)!
		remaining[key]++
	}

	mut result := []Row{}
	mut emitted := map[string]bool{}
	for row in left {
		key := distinct_row_key(row, names)!
		count := remaining[key]
		if o.all && count > 0 {
			remaining[key] = count - 1
		}
		if (o.kind == .intersect) != (count > 0) {
			continue
		}
		if !o.all {
			if key in emitted {
				continue
			}
			emitted[key] = true
		}
		result << row
	}
	return result
}

fn distinct_set_rows(rows []Row, names []string) ![]Row {
	mut result := []Row{}
	mut seen := map[string]bool{}
	for row in rows {
		key := distinct_row_key(row, names)!
		if key !in seen {
			seen[key] = true
			result << row
		}
	}
	return result
}

fn coerce_set_rows(mut input Plan, output Columns, operation string, mut conn Connection) ![]Row {
	columns := input.columns()
	rows := input.execute([]Row{})!
	mut result := []Row{cap: rows.len}
	for row in rows {
		mut data := map[string]Value{}
		for i, column in columns {
			value := row.get(column.name.sub_entity_name)!
			data[output[i].name.id()] = if value.typ == output[i].typ {
				value
			} else {
				cast(mut conn, 'for ${operation}', value, output[i].typ)!
			}
		}
		result << new_row(data)
	}
	return result
}

fn distinct_row_key(row Row, names []string) !string {
	mut key := strings.new_builder(32)
	for name in names {
		value := row.get(name)!
		if value.is_null {
			key.write_u8(`n`)
			continue
		}
		text := match value.typ.typ {
			.is_character { value.string_value().trim_right(' ') }
			.is_real, .is_double_precision {
				number := value.f64_value()
				if number == 0 {
					'0'
				} else if math.is_nan(number) {
					'NaN'
				} else {
					math.f64_bits(number).str()
				}
			}
			.is_timestamp_with_time_zone {
				t := value.time_value()
				if t.infinity != 0 {
					t.infinity_text()
				} else {
					(t.t.unix_micro() - i64(t.time_zone) * minute_period).str()
				}
			}
			.is_timestamp_without_time_zone {
				t := value.time_value()
				if t.infinity != 0 { t.infinity_text() } else { t.i64().str() }
			}
			.is_time_without_time_zone { value.time_value().time_i64().str() }
			.is_time_with_time_zone {
				t := value.time_value()
				'${t.time_i64()}:${t.zone_seconds()}'
			}
			else { value.str() }
		}
		key.write_string('${text.len}:${text}')
	}
	return key.str()
}

fn append_result_order(mut plan Plan, stmt QueryExpression, expressions []DerivedColumn, params map[string]Value, mut conn Connection) ! {
	if stmt.order.len == 0 {
		return
	}
	columns := plan.columns()
	mut order := []SortSpecification{cap: stmt.order.len}
	for spec in stmt.order {
		pos := result_order_position(spec.expr, columns, expressions, params, stmt.body is SetQuery)!
		column := columns[pos]
		id := Identifier{ custom_id: Identifier{ sub_entity_name: column.name.sub_entity_name }.id(), custom_typ: column.typ }
		order << SortSpecification{
			...spec
			bound_expr:           ast_ref(ValueExpression(CommonValueExpression(DatetimePrimary(ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(id))))))
			nulls_last_ascending: true
		}
	}
	plan.operations << new_order_operation(order, params, conn, columns, map[string]Table{})
}

fn result_order_position(expr ValueExpression, columns Columns, expressions []DerivedColumn, params map[string]Value, set_order bool) !int {
	output_position := output_order_position(expr, columns)!
	if output_position >= 0 {
		return output_position
	}
	if set_order {
		if primary := scan_value_primary(expr) {
			if primary is Identifier && primary.entity_name == '' && primary.schema_name == ''
				&& primary.catalog_name == '' {
				return sqlstate_42703(primary.str())
			}
		}
		return error_with_code('ORDER BY after a set operation requires a result column name or position',
			sqlstate_to_int('0A000'))
	}
	text := expr.pstr(params)
	for i, selected in expressions {
		if selected.expr.pstr(params) == text {
			return i
		}
	}
	return error_with_code('ORDER BY expression must appear in the select list',
		sqlstate_to_int('42P10'))
}

fn bind_select_order(specs []SortSpecification, projection ExprOperation, pg_order bool) ![]SortSpecification {
	mut order := []SortSpecification{cap: specs.len}
	for spec in specs {
		output_position := output_order_position(spec.expr, projection.columns())!
		bound := if output_position >= 0 {
			?&ValueExpression(ast_ref(projection.exprs[output_position].expr))
		} else {
			none
		}
		order << SortSpecification{ ...spec, bound_expr: bound, nulls_last_ascending: pg_order }
	}
	return order
}

fn output_order_position(expr ValueExpression, columns Columns) !int {
	if primary := scan_value_primary(expr) {
		if primary is ValueSpecification {
			if primary is Value && primary.typ.uses_int() && primary.typ.typ != .is_boolean {
				pos := primary.int_value()
				if pos < 1 || pos > columns.len {
					return error_with_code('ORDER BY position ${pos} is not in the select list',
						sqlstate_to_int('42P10'))
				}
				return int(pos - 1)
			}
		}
		if primary is Identifier && primary.entity_name == '' && primary.schema_name == ''
			&& primary.catalog_name == '' {
			matches := columns.filter(it.name.sub_entity_name == primary.sub_entity_name)
			if matches.len > 1 {
				return error_with_code('ambiguous ORDER BY column: ${primary}', sqlstate_to_int('42702'))
			}
			if matches.len == 1 {
				return columns.index(matches[0])
			}
		}
	}
	return -1
}
