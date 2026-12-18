module vsql

// Limit pruning to a single table and direct identifiers. Every AND term
// must have contributed a comparison, since SQL rechecks the entire WHERE.
fn (mut plan Plan) push_scan_columns(list SelectList, order []SortSpecification) ! {
	if list !is []DerivedColumn || plan.operations.len == 0 || plan.operations.len > 2 { return }
	source := plan.backend_source() or { return }
	if source.selector != none { return }
	mut columns := []string{}
	if plan.operations.len == 2 {
		op := plan.operations[1]
		if op !is WhereOperation { return }
		filter := op as WhereOperation
		if filter.condition.expr != none { return }
		mut terms := 1
		mut term := ast_ref(filter.condition.term)
		for {
			previous := term.term or { break }
			terms++
			term = previous
		}
		if terms != source.equalities.len + source.ranges.len { return }
		for eq in source.equalities {
			if eq.column !in columns { columns << eq.column }
		}
		for bound in source.ranges {
			if bound.column !in columns { columns << bound.column }
		}
	} else if order.len == 0 {
		return
	}
	items := list as []DerivedColumn
	for item in items {
		name := scan_column_name(item.expr, source.table) or { return }
		if name !in columns { columns << name }
	}
	for key in order {
		name := scan_column_name(key.key_expr(), source.table) or { return }
		if name !in columns { columns << name }
	}
	if columns.len == 0 || columns.len == source.table.columns.len { return }
	mut note := source.scan_note
	if source.conn.explaining && note != '' {
		mut catalog := source.conn.catalogs[source.table_name.catalog_name] or { return }
		if mut backend := catalog.backend {
			note = backend.describe_scan(source.table, ScanRequest{
				columns:    columns
				equality:   source.equality
				equalities: source.equalities
				ranges:     source.ranges
			})!
		}
	}
	plan.operations[0] = TableOperation{ ...source, scan_columns: columns, scan_note: note }
}

fn scan_column_name(expr ValueExpression, table Table) ?string {
	primary := scan_value_primary(expr) or { return none }
	if primary !is Identifier || primary.custom_id != '' { return none }
	column := table.column(primary.sub_entity_name) or { return none }
	return column.name.sub_entity_name
}
