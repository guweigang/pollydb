// planner.v contains the query planner which determines the best strategy for
// finding rows. The plan is built from a stack of operations, where each
// operation may take in rows but will always produce rows that can be fed into
// the next operation.

module vsql

import regex
import time

interface PlanOperation {
	str() string
	// A PlanOperation may return different columns from the input rows. This
	// will return the columns (including their types) from the result of this
	// operation. It's safe to invoke this before execute() and invokes multiple
	// times if needed.
	columns() Columns
mut:
	execute(row []Row) ![]Row
}

fn create_plan(stmt Stmt, params map[string]Value, mut conn Connection) !Plan {
	match stmt {
		DeleteStatementSearched {
			return create_delete_plan(stmt, params, mut conn)
		}
		QueryExpression {
			return create_query_expression_plan(stmt, params, mut conn, Correlation{})
		}
		UpdateStatementSearched {
			return create_update_plan(stmt, params, mut conn)
		}
		else {
			return error('cannot create plan for ${stmt}')
		}
	}
}

fn create_basic_plan(body SimpleTable, offset ?ValueExpression, params map[string]Value, mut conn Connection, allow_virtual bool, correlation Correlation) !(Plan, map[string]Table) {
	match body {
		QuerySpecification {
			return create_select_plan(body, offset, params, mut conn, allow_virtual)
		}
		SetQuery {
			return create_set_plan(body, params, mut conn)
		}
		ParenthesizedQuery {
			plan := create_query_expression_plan(*body.query, params, mut conn, correlation)!
			return plan, map[string]Table{}
		}
		// VALUES
		[]RowValueConstructor {
			mut plan := Plan{}

			plan.operations << new_values_operation(body, new_integer_value(0), correlation, mut
				conn, params)!

			return plan, map[string]Table{}
		}
	}
}

fn create_select_plan(body QuerySpecification, offset ?ValueExpression, params map[string]Value, mut conn Connection, allow_virtual bool) !(Plan, map[string]Table) {
	mut plan := Plan{}
	mut tables := map[string]Table{}
	if from_ref := body.table_expression.from_clause {
		from_clause := *from_ref
		plan, tables = match from_clause {
			TablePrimary {
				source := create_select_plan_without_join(body.table_expression.where_clause, from_clause,
					params, mut conn, allow_virtual)!
				source.plan, {
					source.table.name.id(): source.table
				}
			}
			QualifiedJoin {
				mut source, join_tables := create_join_relation(from_clause, params, mut conn, allow_virtual)!
				if where := body.table_expression.where_clause {
					source.operations << new_where_operation(where, params, conn, source.columns(), join_tables)
				}
				source, join_tables
			}
		}
	} else {
		if body.exprs !is []DerivedColumn {
			return sqlstate_42601('SELECT * requires a FROM clause')
		}
		plan.operations << SelectWithoutFrom{}
		if where := body.table_expression.where_clause {
			plan.operations << new_where_operation(where, params, conn, plan.columns(), tables)
		}
	}
	if conn.pg_inference != none {
		if condition := body.table_expression.where_clause {
			mut compiler := Compiler{ conn: conn, params: params, tables: tables }
			condition.compile(mut compiler)!
		}
	}
	if body.exprs is []DerivedColumn {
		add_group_by_plan(mut plan, body.table_expression, body.exprs, params, mut conn, tables)!
	} else if body.table_expression.group_clause.len > 0 || body.table_expression.having_clause != none {
		return sqlstate_42601('grouped SELECT requires explicit output expressions')
	}
	return plan, tables
}

struct SelectWithoutFrom {}

fn (o SelectWithoutFrom) str() string {
	return 'SINGLE ROW'
}

fn (o SelectWithoutFrom) columns() Columns {
	return []Column{}
}

fn (mut o SelectWithoutFrom) execute(_ []Row) ![]Row {
	return [Row{}]
}

fn create_join_relation(join QualifiedJoin, params map[string]Value, mut conn Connection, allow_virtual bool) !(Plan, map[string]Table) {
	left_plan, left_tables := create_join_input(*join.left_table, params, mut conn, allow_virtual)!
	right_plan, right_tables := create_join_input(*join.right_table, params, mut conn, allow_virtual)!
	mut plan := Plan{}
	plan.subplans['\$1'] = left_plan
	plan.subplans['\$2'] = right_plan
	mut tables := left_tables.clone()
	for key, table in right_tables {
		if key in tables {
			return sqlstate_42601('duplicate table in JOIN: ${table.name}')
		}
		tables[key] = table
	}
	if conn.pg_inference != none {
		if condition := join.specification {
			mut compiler := Compiler{conn: conn, params: params, tables: tables}
			_ = condition.compile(mut compiler)!
		}
	}
	plan.operations << new_join_operation(left_plan.columns(), join.join_type,
		right_plan.columns(), join.specification, params, conn, plan, tables)
	return plan, tables
}

fn create_join_input(reference TableReference, params map[string]Value, mut conn Connection, allow_virtual bool) !(Plan, map[string]Table) {
	match reference {
		QualifiedJoin {
			return create_join_relation(reference, params, mut conn, allow_virtual)
		}
		TablePrimary {
			source := create_select_plan_without_join(none, reference, params, mut conn, allow_virtual)!
			return source.plan, {
				source.table.name.id(): source.table
			}
		}
	}
}

fn create_select_plan_without_join(condition ?BooleanValueExpression, from_clause TablePrimary, params map[string]Value, mut conn Connection, allow_virtual bool) !RelationPlan {
	mut plan := Plan{}
	mut covered_by_pk := false
	mut table := Table{}

	match from_clause.body {
		Identifier {
			name := from_clause.body
			if allow_virtual && name.catalog_name == '' && name.schema_name == '' {
				if binding := conn.common_tables[name.entity_name] {
					alias := if from_clause.correlation.name.sub_entity_name == '' {
						binding.alias
					} else {
						Correlation{
							name:    from_clause.correlation.name
							columns: if from_clause.correlation.columns.len == 0 {
								binding.alias.columns
							} else {
								from_clause.correlation.columns
							}
						}
					}
					return aliased_query_plan(binding.plan, alias, condition, params, mut conn)
				}
			}
			if allow_virtual && from_clause.correlation.name.sub_entity_name != '' {
				bare := create_select_plan_without_join(none, TablePrimary{ body: name },
					params, mut conn, allow_virtual)!
				return aliased_query_plan(bare.plan, from_clause.correlation, condition, params, mut conn)
			}
			resolved := conn.resolve_schema_identifier(name)!
			mut catalog := conn.catalogs[resolved.catalog_name] or {
				return error('unknown catalog: ${resolved.catalog_name}')
			}
			table_name := conn.pg_catalog_relation_name(catalog, resolved)!
			table_name_id := table_name.storage_id()

			source := if allow_virtual {
				catalog.virtual_table(table_name_id, conn.builtin_view_scope)
			} else {
				none
			}
			if virtual := source {
				plan.operations << VirtualTableOperation{table_name_id, virtual}
				table = virtual.table()
				if where := condition {
					operation := plan.operations.last()
					plan.operations << new_where_operation(where, params, conn, operation.columns(),
						{
							table.name.id(): table
						})
				}
			} else if view := catalog.lookup_view(table_name) {
				if !allow_virtual {
					return error_with_code('view is read-only: ${table_name}', sqlstate_to_int('0A000'))
				}
				view_plan := create_view_plan(view, params, mut conn)!
				plan = view_plan.plan
				table = view_plan.table
				if where := condition {
					plan.operations << new_where_operation(where, params, conn, table.columns,
						{
							table.name.id(): table
						})
				}
			} else {
				table = catalog.lookup_table(table_name)!

				// This is a special case to handle "PRIMARY KEY = INTEGER".
				if catalog.backend == none && table.primary_key.len > 0 {
					if where := condition {
						where_str := where.pstr(params)
						mut re := regex.regex_opt('^(\\w+) = (\\d+)$') or {
							return error('cannot compile regexp: ${err}')
						}
						if re.matches_string(where_str) {
							parts := where_str.split(' = ')
							if parts[0] == table.primary_key[0] {
								covered_by_pk = true
								plan.operations << new_primary_key_operation(table, new_numeric_value(parts[1]),
									new_numeric_value(parts[1]), params, conn)
							}
						}
					}
				}

				if !covered_by_pk {
					mut request := ScanRequest{}
					mut scan_note := ''
					if mut backend := catalog.backend {
						request = ScanRequest{
							...scan_comparisons(condition, table, params, conn)
							selector: scan_markdown_selector(condition, table, params, mut conn)
						}
						if conn.explaining && (request.selector != none || request.equalities.len > 0 || request.ranges.len > 0) {
							scan_note = backend.describe_scan(table, request)!
						}
					}
					plan.operations << TableOperation{
						selector:   request.selector
						equalities: request.equalities
						ranges:     request.ranges
						equality:   request.equality
						scan_note:  scan_note
						table_name: table_name
						table:      table
						params:     params
						conn:       conn
						subplans:   plan.subplans
					}
				}

				if !covered_by_pk {
					if where := condition {
						last_operation := plan.operations[plan.operations.len - 1]
						tables := {
							table.name.id(): table
						}
						plan.operations << new_where_operation(where, params, conn, last_operation.columns(),
							tables)
					}
				}
			}
		}
		RoutineInvocation {
			if !allow_virtual {
				return sqlstate_42601('table functions are read-only')
			}
			operation := new_table_function_operation(from_clause.body, from_clause.correlation,
				params, mut conn)!
			return RelationPlan{ plan: computed_table_plan(operation, condition, params, conn), table: operation.table }
		}
		SnapshotTableReference {
			if !allow_virtual {
				return sqlstate_42601('historical tables are read-only')
			}
			operation := new_snapshot_table_operation(from_clause.body, from_clause.correlation,
				params, mut conn)!
			return RelationPlan{ plan: computed_table_plan(operation, condition, params, conn), table: operation.table }
		}
		QueryExpression {
			// TODO(elliotchance): Needs to increment.
			mut table_name := Identifier{
				custom_id: '\$1'
			}

			if from_clause.correlation.name.sub_entity_name != '' {
				table_name = from_clause.correlation.name
			}

			subplan := create_query_expression_plan(from_clause.body, params, mut conn,
				from_clause.correlation)!
			plan.subplans[table_name.id()] = subplan

			mut subplan_columns := []Column{}
			for col in subplan.columns() {
				subplan_columns << Column{Identifier{
					entity_name:     table_name.id()
					sub_entity_name: col.name.sub_entity_name
				}, col.typ, col.not_null}
			}

			// NOTE: This has to be assigned to a variable otherwise the value
			// is lost. This must be a bug in V.
			table = Table{
				name:    table_name
				columns: subplan_columns
			}

			plan.operations << TableOperation{
				table_name:       table_name
				table_is_subplan: true
				table:            table
				params:           params
				conn:             conn
				subplans:         plan.subplans
			}
			if where := condition {
				plan.operations << new_where_operation(where, params, conn, table.columns,
					{
						table.name.id(): table
					})
			}
		}
	}
	return RelationPlan{ plan: plan, table: table }
}

fn add_group_by_plan(mut plan Plan, expression TableExpression, select_exprs []DerivedColumn, params map[string]Value, mut conn Connection, tables map[string]Table) ! {
	// There can be an explicit GROUP BY clause. However, if any of the
	// expressions contain an aggregate function we need to have an implicit
	// GROUP BY for the whole set.
	mut c := Compiler{
		conn:   conn
		params: params
		tables: tables
	}
	for expr in select_exprs {
		_ = expr.expr.compile(mut c)!
	}
	if having := expression.having_clause {
		condition := having.compile(mut c)!
		if condition.typ.typ != .is_boolean {
			return sqlstate_42601('HAVING requires a Boolean condition')
		}
	}
	group_clause := expression.group_clause
	if group_clause.len == 0 && c.aggregates.len == 0 && expression.having_clause == none {
		return
	}

	mut order := []SortSpecification{}
	for col in group_clause {
		order << SortSpecification{
			expr:   ValueExpression(BooleanValueExpression{
				term: BooleanTerm{
					factor: BooleanTest{
						expr: ast_ref(BooleanPrimary(BooleanPredicand(NonparenthesizedValueExpressionPrimary(col))))
					}
				}
			})
			is_asc: true
		}
	}

	// We do not need to sort the set if the all rows belong to the same set.
	if group_clause.len > 0 {
		plan.operations << new_order_operation(order, params, conn, plan.columns(), tables)
	}

	plan.operations << new_group_operation(c.aggregates, group_clause, params, mut conn, tables)!
	if having := expression.having_clause {
		plan.operations << new_where_operation(having, params, conn, plan.columns(), tables)
	}
}

fn create_delete_plan(stmt DeleteStatementSearched, params map[string]Value, mut conn Connection) !Plan {
	select_stmt := QuerySpecification{
		exprs:            AsteriskExpr(true)
		table_expression: TableExpression{
			from_clause:  ast_ref(TableReference(TablePrimary{ body: stmt.table_name }))
			where_clause: stmt.where
		}
	}

	plan, _ := create_select_plan(select_stmt, none, params, mut conn, false)!

	return plan
}

fn create_update_plan(stmt UpdateStatementSearched, params map[string]Value, mut conn Connection) !Plan {
	select_stmt := QuerySpecification{
		exprs:            AsteriskExpr(true)
		table_expression: TableExpression{
			from_clause:  ast_ref(TableReference(TablePrimary{ body: stmt.table_name }))
			where_clause: stmt.where
		}
	}

	plan, _ := create_select_plan(select_stmt, none, params, mut conn, false)!

	return plan
}

fn create_query_expression_plan(stmt QueryExpression, params map[string]Value, mut conn Connection, correlation Correlation) !Plan {
	if stmt.common.len > 0 {
		scoped := *conn
		mut local := &Connection{ ...scoped, common_tables: scoped.common_tables.clone() }
		mut defined := map[string]bool{}
		mut write_ctes := []&MaterializedCteState{}
		for definition in stmt.common {
			name := definition.name.sub_entity_name
			if name in defined {
				return sqlstate_42601('duplicate common table expression: ${name}')
			}
			mut plan := Plan{}
			if write_stmt := definition.write_stmt {
				cols := describe_cte_write_columns(write_stmt, params, mut local)!
				mut state := &MaterializedCteState{
					stmt:    write_stmt
					params:  params
					columns: cols
					conn:    conn
				}
				write_ctes << state
				plan.operations << MaterializedCteOperation{ state: state }
			} else if cte_query := definition.query {
				plan = create_query_expression_plan(*cte_query, params, mut local, Correlation{})!
			} else {
				return sqlstate_42601('empty common table expression: ${name}')
			}
			if definition.aliases.len > 0 && definition.aliases.len != plan.columns().len {
				return sqlstate_42601('common table expression ${name} has the wrong number of columns')
			}
			defined[name] = true
			local.common_tables[name] = BoundCommonTable{
				plan:  plan
				alias: Correlation{ name: definition.name, columns: definition.aliases }
			}
		}
		mut body_plan := plan_query_body(stmt, params, mut local, correlation)!
		body_plan.pre_exec_ctes << write_ctes
		return body_plan
	}
	return plan_query_body(stmt, params, mut conn, correlation)
}

fn plan_query_body(stmt QueryExpression, params map[string]Value, mut conn Connection, correlation Correlation) !Plan {
	if conn.pg_inference != none {
		mut compiler := Compiler{conn: conn, params: params}
		if count := stmt.fetch {
			conn.hint_pg_parameter(count.compile(mut compiler)!.parameter_name, .is_bigint)!
		}
		if count := stmt.offset {
			conn.hint_pg_parameter(count.compile(mut compiler)!.parameter_name, .is_bigint)!
		}
	}
	mut plan, tables := create_basic_plan(stmt.body, stmt.offset, params, mut conn, true,
		correlation)!
	add_window_plan(mut plan, stmt, params, mut conn, tables)!
	if stmt.body is SetQuery || stmt.body is ParenthesizedQuery {
		append_result_order(mut plan, stmt, [], params, mut conn)!
		if stmt.fetch != none || stmt.offset != none {
			plan.operations << new_limit_operation(stmt.fetch, stmt.offset, params, mut conn, plan.columns())
		}
		return plan
	}
	if stmt.body is QuerySpecification && stmt.body.distinct {
		mut projection := new_expr_operation(mut conn, params, stmt.body.exprs, tables)!
		require_unique_output_names(projection.columns())!
		projection.distinct = true
		plan.operations << projection
		append_result_order(mut plan, stmt, projection.exprs, params, mut conn)!
		if stmt.fetch != none || stmt.offset != none {
			plan.operations << new_limit_operation(stmt.fetch, stmt.offset, params, mut conn, plan.columns())
		}
		return plan
	}
	if stmt.lock.mode == .none {
		plan.push_scan_limit(stmt)
	}
	if stmt.order.len == 0 && stmt.body is QuerySpecification {
		plan.push_scan_columns(stmt.body.exprs, [])!
	}

	if stmt.order.len > 0 {
		if stmt.body is QuerySpecification {
			projection := new_expr_operation(mut conn, params, stmt.body.exprs, tables)!
			order := bind_select_order(stmt.order, projection, conn.pg_sort_order)!
			plan.push_scan_columns(stmt.body.exprs, order)!
			if stmt.lock.mode != .none || !plan.try_ordered_scan(order)! {
				plan.operations << new_order_operation(order, params, conn, plan.columns(), tables)
			}
		} else {
			append_result_order(mut plan, stmt, [], params, mut conn)!
		}
	}

	if stmt.lock.mode != .none && stmt.lock.wait == .skip_locked {
		if source := plan.backend_source() {
			plan.operations << RowLockOperation{
				table:   source.table
				clause:  stmt.lock
				columns: plan.columns()
				conn:    conn
			}
		}
	}

	if stmt.fetch != none || stmt.offset != none {
		plan.operations << new_limit_operation(stmt.fetch, stmt.offset, params, mut conn,
			plan.columns())
	}

	if stmt.lock.mode != .none && stmt.lock.wait != .skip_locked {
		if source := plan.backend_source() {
			plan.operations << RowLockOperation{
				table:   source.table
				clause:  stmt.lock
				columns: plan.columns()
				conn:    conn
			}
		}
	}

	if stmt.body is QuerySpecification {
		plan.operations << new_expr_operation(mut conn, params, stmt.body.exprs, tables)!
	}

	return plan
}

// The Plan itself is a PlanOperation. This allows more complex operations to be
// nested later.
struct Plan {
mut:
	operations    []PlanOperation
	params        map[string]Value
	// subplans represent the subqueries. These are indexed by name and may be
	// referenced by expressions.
	subplans      map[string]Plan
	pre_exec_ctes []&MaterializedCteState
}

fn (mut o Plan) execute(_ []Row) ![]Row {
	for mut cte in o.pre_exec_ctes {
		cte.ensure_executed()!
	}
	mut rows := []Row{}
	mut consumed := 0
	if source := o.backend_source() {
		mut pipeline := o.compile_backend_scan(source)!
		consumed = pipeline.consumed
		mut ordered := false
		if consumed < o.operations.len {
			mut operation := o.operations[consumed]
			if mut operation is OrderOperation {
				offset, keep, next := o.order_window(consumed)!
				rows = operation.sorted([], pipeline, offset, keep)!
				consumed = next
				ordered = true
			}
		}
		if !ordered {
			for {
				row, found := pipeline.next()!
				if !found { break }
				rows << row
			}
		}
	}

	for consumed < o.operations.len {
		mut operation := o.operations[consumed]
		if mut operation is OrderOperation {
			offset, keep, next := o.order_window(consumed)!
			rows = operation.sorted(rows, none, offset, keep)!
			consumed = next
		} else {
			rows = operation.execute(rows)!
			consumed++
		}
	}

	return rows
}

fn (p Plan) str() string {
	return p.operations.map(it.str()).join('\n')
}

fn (p Plan) columns() Columns {
	// The columns at the end of the plan will always be whatever the last
	// operation returns.
	return p.operations[p.operations.len - 1].columns()
}

fn (p Plan) explain(elapsed_parse time.Duration) Result {
	mut rows := []Row{}

	for name, subplan in p.subplans {
		rows << new_row({
			'EXPLAIN': new_varchar_value(name + ':')
		})
		for line in subplan.str().split('\n') {
			rows << new_row({
				'EXPLAIN': new_varchar_value('  ' + line)
			})
		}
	}

	for operation in p.operations {
		rows << new_row({
			'EXPLAIN': new_varchar_value(operation.str())
		})
	}

	return new_result([
		Column{Identifier{ sub_entity_name: 'EXPLAIN' }, new_type('VARCHAR', 0, 0), false},
	], rows, elapsed_parse, 0)
}

// A ExprOperation executes expressions for each row.
struct ExprOperation {
mut:
	conn    &Connection
	params  map[string]Value
	exprs   []DerivedColumn
	columns []Column
	tables  map[string]Table
	distinct bool
}

fn new_expr_operation(mut conn Connection, params map[string]Value, select_list SelectList, tables map[string]Table) !ExprOperation {
	mut exprs := []DerivedColumn{}
	mut columns := []Column{}

	match select_list {
		AsteriskExpr {
			for _, table in tables {
				columns << table.columns
				for column in table.columns {
					exprs << DerivedColumn{ValueExpression(CommonValueExpression(DatetimePrimary(ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(column.name))))), Identifier{
						sub_entity_name: column.name.sub_entity_name
					}}
				}
			}
		}
		QualifiedAsteriskExpr {
			qualifier := select_list.table_name.sub_entity_name
			matches := tables.values().filter(it.name.entity_name == qualifier
				|| it.name.sub_entity_name == qualifier || it.name.id() == qualifier)
			if matches.len == 0 {
				return sqlstate_42p01('table', conn.resolve_identifier(select_list.table_name).str())
			}
			if matches.len > 1 {
				return error_with_code('ambiguous relation: ${qualifier}', sqlstate_to_int('42702'))
			}
			table := matches[0]
			columns = table.columns
			for column in table.columns {
				exprs << DerivedColumn{ValueExpression(BooleanValueExpression{
					term: BooleanTerm{
						factor: BooleanTest{
							expr: ast_ref(BooleanPrimary(BooleanPredicand(NonparenthesizedValueExpressionPrimary(column.name))))
						}
					}
				}), Identifier{
					sub_entity_name: column.name.sub_entity_name
				}}
			}
		}
		[]DerivedColumn {
			for i, column in select_list {
				mut column_name := 'COL${i + 1}'
				if column.as_clause.sub_entity_name != '' {
					column_name = column.as_clause.sub_entity_name
				} else if column.expr is BooleanValueExpression {
					e := *column.expr.term.factor.expr
					if e is BooleanPredicand {
						if e is NonparenthesizedValueExpressionPrimary {
							if e is Identifier {
								column_name = e.sub_entity_name
							}
						}
					}
				}

				expr := column.expr
				col := Identifier{
					sub_entity_name: column_name
				}
				mut c := Compiler{
					conn:   conn
					params: params
					tables: tables
				}

				columns << Column{col, expr.compile(mut c)!.typ, false}

				exprs << DerivedColumn{expr, col}
			}
		}
	}

	return ExprOperation{conn: conn, params: params, exprs: exprs, columns: columns, tables: tables}
}

fn (o ExprOperation) str() string {
	if o.distinct {
		return 'DISTINCT (${o.columns()})'
	}
	return 'EXPR (${o.columns()})'
}

fn (o ExprOperation) columns() Columns {
	return o.columns
}

struct CompiledProjection {
	name string
	expr CompileResult
}

fn (o ExprOperation) compile_projections() ![]CompiledProjection {
	mut c := Compiler{
		conn:   o.conn
		params: o.params
		tables: o.tables
	}
	mut projections := []CompiledProjection{cap: o.exprs.len}
	for expr in o.exprs {
		projections << CompiledProjection{
			name: expr.as_clause.id()
			expr: expr.expr.compile(mut c)!
		}
	}
	return projections
}

fn project_sql_row(projections []CompiledProjection, mut conn Connection, row Row, params map[string]Value) !Row {
	mut data := map[string]Value{}
	for projection in projections {
		data[projection.name] = projection.expr.run(mut conn, row, params)!
	}
	return new_row(data)
}

fn (mut o ExprOperation) execute(rows []Row) ![]Row {
	if rows.len == 0 {
		return []Row{}
	}
	projections := o.compile_projections()!
	mut new_rows := []Row{cap: rows.len}
	mut seen := map[string]bool{}
	names := if o.distinct { projections.map(it.name) } else { []string{} }
	for row in rows {
		projected := project_sql_row(projections, mut o.conn, row, o.params)!
		if o.distinct {
			key := distinct_row_key(projected, names)!
			if key in seen {
				continue
			}
			seen[key] = true
		}
		new_rows << projected
	}
	return new_rows
}
