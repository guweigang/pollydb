module vsql

pub struct ScanOrder {
pub:
	column      string
	desc        bool
	nulls_first bool
}

// A nonempty description guarantees that open_scan honors the requested order.
pub interface OrderedScanBackend {
mut:
	describe_ordered_scan(table Table, request ScanRequest) !string
}

fn (spec SortSpecification) nulls_first() bool {
	return match spec.null_order {
		.first { true }
		.last { false }
		.default_order { spec.is_asc != spec.nulls_last_ascending }
	}
}

fn (mut plan Plan) try_ordered_scan(order []SortSpecification) !bool {
	if plan.operations.len != 1 && (plan.operations.len != 2 || plan.operations[1] !is WhereOperation) {
		return false
	}
	source := plan.backend_source() or { return false }
	if source.selector != none { return false }
	mut keys := []ScanOrder{}
	for spec in order {
		primary := scan_value_primary(spec.key_expr()) or { return false }
		if primary !is Identifier { return false }
		name := source.conn.resolve_identifier(primary as Identifier)
		table := source.table.name
		if name.catalog_name != table.catalog_name || name.schema_name != table.schema_name
			|| (name.entity_name != '' && name.entity_name != table.entity_name) {
			return false
		}
		column := source.table.column(name.sub_entity_name) or { return false }
		if column.typ.typ !in [.is_smallint, .is_integer, .is_bigint] { return false }
		keys << ScanOrder{column.name.sub_entity_name, !spec.is_asc, spec.nulls_first()}
	}
	mut catalog := source.conn.catalogs[source.table_name.catalog_name] or { return false }
	if mut backend := catalog.backend {
		if mut backend is OrderedScanBackend {
			note := backend.describe_ordered_scan(source.table, ScanRequest{ equalities: source.equalities, ranges: source.ranges, order: keys })!
			if note != '' {
				plan.operations[0] = TableOperation{ ...source, scan_order: keys, scan_note: note }
				return true
			}
		}
	}
	return false
}
