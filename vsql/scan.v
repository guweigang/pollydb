module vsql

fn scan_comparisons(where ?BooleanValueExpression, table Table, params map[string]Value, conn &Connection) ScanRequest {
	mut equalities := []ScanEquality{}
	mut ranges := []ScanRange{}
	clause := where or { return ScanRequest{} }
	if clause.expr != none { return ScanRequest{} }
	mut term := ast_ref(clause.term)
	for {
		if test := scan_test_comparison(term.factor, table, params, conn) {
			if test.op == '=' {
				equalities << ScanEquality{test.column, test.value}
			} else {
				ranges << test
			}
		}
		term = term.term or { break }
	}
	return ScanRequest{
		equalities: equalities
		ranges: ranges
		equality: if clause.term.term == none && equalities.len == 1 { equalities[0] } else { none }
	}
}

fn scan_test_comparison(test BooleanTest, table Table, params map[string]Value, conn &Connection) ?ScanRange {
	if test.value != none || test.inverse {
		return none
	}
	primary := *test.expr
	if primary !is Predicate {
		return none
	}
	predicate := primary as Predicate
	if predicate !is ComparisonPredicate {
		return none
	}
	comparison := predicate as ComparisonPredicate
	if comparison.op !in ['=', '>', '<', '>=', '<='] { return none }
	if pair := scan_equality(comparison.left, comparison.right, comparison.op, table, params, conn) {
		return ScanRange{pair.column, comparison.op, pair.value}
	}
	pair := scan_equality(comparison.right, comparison.left, comparison.op, table, params, conn) or { return none }
	op := match comparison.op {
		'>' { '<' }
		'<' { '>' }
		'>=' { '<=' }
		'<=' { '>=' }
		else { '=' }
	}
	return ScanRange{pair.column, op, pair.value}
}

fn scan_equality(left RowValueConstructorPredicand, right RowValueConstructorPredicand, op string, table Table, params map[string]Value, conn &Connection) ?ScanEquality {
	column_primary := scan_primary(left) or { return none }
	if column_primary !is Identifier {
		return none
	}
	name := column_primary as Identifier
	qualifier := conn.resolve_identifier(name)
	if qualifier.catalog_name != table.name.catalog_name || qualifier.schema_name != table.name.schema_name
		|| (qualifier.entity_name != '' && qualifier.entity_name != table.name.entity_name) {
		return none
	}
	column := table.column(name.sub_entity_name) or { return none }
	literal := scan_primary(right) or { return none }
	if literal !is ValueSpecification {
		return none
	}
	specification := literal as ValueSpecification
	// Resolve only direct parameters from this execution. The cached AST
	// stays independent of bindings and SQL retains responsibility for casts.
	value := match specification {
		Value { specification }
		GeneralValueSpecification {
			if specification !is HostParameterName { return none }
			params[specification.name] or { return none }
		}
	}
	if value.is_null || value.untyped_parameter {
		return none
	}
	if column.typ.typ in [.is_smallint, .is_integer, .is_bigint]
		&& value.typ.typ in [.is_smallint, .is_integer, .is_bigint] {
		return ScanEquality{column.name.sub_entity_name, value}
	}
	if op == '=' && column.typ.typ == .is_varchar
		&& value.typ.typ in [.is_varchar, .is_character] {
		return ScanEquality{column.name.sub_entity_name, value}
	}
	return none
}

fn scan_primary(expr RowValueConstructorPredicand) ?NonparenthesizedValueExpressionPrimary {
	match expr {
		BooleanPredicand {
			if expr is NonparenthesizedValueExpressionPrimary {
				return expr as NonparenthesizedValueExpressionPrimary
			}
		}
		CommonValueExpression {
			if expr is NumericValueExpression && expr.n == none && expr.term.term == none {
				factor := expr.term.factor
				if factor is RoutineInvocation {
					return NonparenthesizedValueExpressionPrimary(factor as RoutineInvocation)
				}
				if factor is ValueExpressionPrimary {
					primary := factor as ValueExpressionPrimary
					if primary is NonparenthesizedValueExpressionPrimary {
						return primary as NonparenthesizedValueExpressionPrimary
					}
				}
			}
			if expr is CharacterValueExpression {
				if expr is CharacterPrimary {
					if expr is ValueExpressionPrimary {
						primary := expr as ValueExpressionPrimary
						if primary is NonparenthesizedValueExpressionPrimary {
							return primary as NonparenthesizedValueExpressionPrimary
						}
					}
				}
			}
		}
	}
	return none
}

fn (mut plan Plan) push_scan_limit(stmt QueryExpression) {
	if plan.operations.len != 1 || stmt.order.len != 0 {
		return
	}
	operation := plan.operations[0]
	if operation is TableOperation {
		mut scan := operation as TableOperation
		if !scan.table_is_subplan {
			scan.scan_limit = scan_window(stmt.fetch, stmt.offset)
			plan.operations[0] = scan
		}
	}
}

fn scan_window(fetch ?ValueExpression, offset ?ValueExpression) int {
	window_expr := fetch or { return 0 }
	window := scan_value_primary(window_expr) or { return 0 }
	if window !is ValueSpecification {
		return 0
	}
	window_spec := window as ValueSpecification
	if window_spec !is Value {
		return 0
	}
	size_value := window_spec as Value
	if size_value.is_null || !size_value.typ.uses_int() {
		return 0
	}
	mut start := i64(0)
	if skip_expr := offset {
		skip := scan_value_primary(skip_expr) or { return 0 }
		if skip !is ValueSpecification {
			return 0
		}
		skip_spec := skip as ValueSpecification
		if skip_spec !is Value {
			return 0
		}
		skip_value := skip_spec as Value
		if skip_value.is_null || !skip_value.typ.uses_int() {
			return 0
		}
		start = skip_value.int_value()
	}
	return scan_window_size(start, size_value.int_value())
}

fn scan_window_size(start i64, size i64) int {
	// Bound the hint without overflowing even when SQL literals are BIGINT.
	if start < 0 || start > 2147483647 || size <= 0 || size > 2147483647 - start {
		return 0
	}
	return int(start + size)
}

// RowScanPipeline owns the per-row portion of a plan and pulls from storage
// only as the caller asks for more rows.
@[heap]
struct RowScanPipeline {
	condition   ?CompileResult
	projections []CompiledProjection
	project     bool
	consumed    int
mut:
	scan      TableOperation
	cursor    ?ScanCursor
	skip      i64
	remaining i64
}

fn (plan Plan) backend_source() ?TableOperation {
	if plan.operations.len > 0 {
		first := plan.operations[0]
		if first is TableOperation && first.has_backend_cursor() {
			return first
		}
	}
	return none
}

fn (plan Plan) compile_backend_scan(scan TableOperation) !&RowScanPipeline {
	mut consumed := 1
	mut condition := ?CompileResult(none)
	if consumed < plan.operations.len {
		next := plan.operations[consumed]
		if next is WhereOperation {
			mut c := Compiler{
				conn:   scan.conn
				params: next.params
				tables: next.tables
			}
			condition = next.condition.compile(mut c)!
			consumed++
		}
	}

	mut skip := i64(0)
	mut fetch := ?i64(none)
	if consumed < plan.operations.len {
		mut next := plan.operations[consumed]
		if mut next is LimitOperation {
			skip, fetch = next.bounds()!
			consumed++
		}
	}

	mut projections := []CompiledProjection{}
	mut project := false
	if consumed < plan.operations.len {
		next := plan.operations[consumed]
		if next is ExprOperation && !next.distinct {
			projections = next.compile_projections()!
			project = true
			consumed++
		}
	}
	// Only an adjacent LIMIT can size the first read. A residual predicate
	// may require more batches, so keep this separate from the hard cap.
	hint := if count := fetch { scan_window_size(skip, count) } else { 0 }
	return &RowScanPipeline{
		scan:        TableOperation{ ...scan, batch_hint: hint }
		condition:   condition
		projections: projections
		project:     project
		consumed:    consumed
		skip:        skip
		remaining:   fetch or { max_i64 }
	}
}

fn (mut pipeline RowScanPipeline) next() !(Row, bool) {
	if pipeline.remaining == 0 {
		return Row{}, false
	}
	if pipeline.cursor == none {
		pipeline.cursor = pipeline.scan.open_backend_cursor()!
	}
	if mut cursor := pipeline.cursor {
		for {
			stored, found := cursor.next()!
			if !found {
				pipeline.remaining = 0
				break
			}
			row := stored.scan_row(pipeline.scan.table, pipeline.scan.scan_columns)!
			if predicate := pipeline.condition {
				if !is_true_predicate(predicate.run(mut pipeline.scan.conn, row, pipeline.scan.params)!)! {
					continue
				}
			}
			if pipeline.skip > 0 {
				pipeline.skip--
				continue
			}
			pipeline.remaining--
			if pipeline.project {
				return project_sql_row(pipeline.projections, mut pipeline.scan.conn, row, pipeline.scan.params)!, true
			}
			return row, true
		}
	}
	return Row{}, false
}

fn scan_markdown_selector(where ?BooleanValueExpression, table Table, params map[string]Value, mut conn Connection) ?ScanSelector {
	clause := where or { return none }
	if clause.expr != none {
		return none
	}
	mut conjunction := ast_ref(clause.term)
	for {
		test := conjunction.factor
		if test.value == none && !test.inverse {
			primary := *test.expr
			if primary is Predicate {
				if selector := markdown_predicate(primary as Predicate, table, params, mut conn) {
					return selector
				}
			}
		}
		conjunction = conjunction.term or { return none }
	}
	return none
}

fn markdown_predicate(predicate Predicate, table Table, params map[string]Value, mut conn Connection) ?ScanSelector {
	match predicate {
		ComparisonPredicate {
			if predicate.op != '=' {
				return none
			}
			if selector := markdown_scan_candidate(predicate.left, predicand_value(predicate.right),
				false, table, params, mut conn) {
				return selector
			}
			return markdown_scan_candidate(predicate.right, predicand_value(predicate.left),
				false, table, params, mut conn)
		}
		CharacterLikePredicate {
			if predicate.not {
				return none
			}
			left := predicate.left or { return none }
			return markdown_scan_candidate(left, ValueExpression(CommonValueExpression(predicate.right)),
				true, table, params, mut conn)
		}
		else { return none }
	}
}

fn predicand_value(expr RowValueConstructorPredicand) ValueExpression {
	return match expr {
		CommonValueExpression { ValueExpression(expr) }
		BooleanPredicand {
			ValueExpression(BooleanValueExpression{
				term: BooleanTerm{
					factor: BooleanTest{ expr: ast_ref(BooleanPrimary(expr)) }
				}
			})
		}
	}
}

fn markdown_scan_candidate(left RowValueConstructorPredicand, right ValueExpression, prefix bool, table Table, params map[string]Value, mut conn Connection) ?ScanSelector {
	primary := scan_primary(left) or { return none }
	if primary !is RoutineInvocation {
		return none
	}
	call := primary as RoutineInvocation
	if call.function_name !in ['MARKDOWN_SELECTOR', 'MARKDOWN_METRIC'] || call.args.len != 2 {
		return none
	}
	column := scan_value_primary(call.args[0]) or { return none }
	if column !is Identifier {
		return none
	}
	name := column as Identifier
	qualified := conn.resolve_identifier(name)
	if qualified.catalog_name != table.name.catalog_name || qualified.schema_name != table.name.schema_name
		|| (qualified.entity_name != '' && qualified.entity_name != table.name.entity_name) {
		return none
	}
	mut compiler := Compiler{ conn: conn, params: params }
	selector := scalar_scan_constant(call.args[1], mut compiler) or { return none }
	literal := scalar_scan_constant(right, mut compiler) or { return none }
	if !selector.typ.uses_string()
		|| (call.function_name == 'MARKDOWN_SELECTOR' && !literal.typ.uses_string())
		|| (call.function_name == 'MARKDOWN_METRIC' && (!literal.typ.uses_int() || prefix)) {
		return none
	}
	mut value := literal
	if prefix {
		pattern := literal.string_value()
		if !pattern.ends_with('%') || pattern.len < 2 || pattern[..pattern.len - 1].contains_any('%_') {
			return none
		}
		value = new_varchar_value(pattern[..pattern.len - 1])
	}
	return ScanSelector{
		column:   name.sub_entity_name
		selector: selector.string_value()
		value:    value
		prefix:   prefix
	}
}

fn scan_value_primary(expr ValueExpression) ?NonparenthesizedValueExpressionPrimary {
	match expr {
		CommonValueExpression {
			cve := expr
			match cve {
				CharacterValueExpression {
					if cve is CharacterPrimary {
						cp := cve as CharacterPrimary
						if cp is ValueExpressionPrimary {
							vp := cp as ValueExpressionPrimary
							if vp is NonparenthesizedValueExpressionPrimary {
								return vp as NonparenthesizedValueExpressionPrimary
							}
						}
					}
				}
				DatetimePrimary {
					dp := cve
					if dp is ValueExpressionPrimary {
						vp := dp as ValueExpressionPrimary
						if vp is NonparenthesizedValueExpressionPrimary {
							return vp as NonparenthesizedValueExpressionPrimary
						}
					}
				}
				else {}
			}
			return scan_primary(RowValueConstructorPredicand(cve))
		}
		BooleanValueExpression {
			if expr.expr != none || expr.term.term != none || expr.term.factor.value != none
				|| expr.term.factor.inverse {
				return none
			}
			primary := *expr.term.factor.expr
			if primary is BooleanPredicand {
				return scan_primary(RowValueConstructorPredicand(primary as BooleanPredicand))
			}
			return none
		}
	}
}

fn scalar_scan_constant(expr ValueExpression, mut compiler Compiler) ?Value {
	primary := scan_value_primary(expr) or { return none }
	if primary !is ValueSpecification {
		return none
	}
	compiled := primary.compile(mut compiler) or { return none }
	value := compiled.run(mut compiler.conn, Row{}, compiler.params) or { return none }
	return if value.is_null { ?Value(none) } else { ?Value(value) }
}
