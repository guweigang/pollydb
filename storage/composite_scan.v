module storage

// Bounds are relative to the physical index prefix. Each component ends
// in zero, so advancing past one component skips every suffix and row ID.
pub struct CompositeRange {
	index string
	keys  []string
	start []u8
	end   []u8
pub:
	equalities int
	ranged     bool
}

fn composite_component(value ColumnValue, column ColumnDef) ![]u8 {
	mut field := TypedValueEncoder.encode_index_value(value, column)!.hex().bytes()
	field << u8(0)
	return field
}

pub fn (index SchemaIndexDef) composite_range(table TableDef, predicates []IndexRangePredicate) !CompositeRange {
	if !index.is_composite() { return error('expected composite index') }
	mut tuple := []u8{}
	mut count := 0
	for i, name in index.key_columns {
		for predicate in predicates {
			if predicate.column == name && predicate.op == 'eq' {
				tuple << composite_component(predicate.value, table.column(name)!)!
				count++
				break
			}
		}
		if count == i { break }
	}
	if count == 0 { return error('missing leading equality') }
	base := TypedValueEncoder.encode_index_value(ColumnValue(tuple), index.value_column(table)!)!
	mut start := base.clone()
	mut end := prefix_upper_bound(base)!
	mut ranged := false
	if count < index.key_columns.len {
		name := index.key_columns[count]
		column := table.column(name)!
		for predicate in predicates {
			if predicate.column != name || predicate.op !in ['>', '>=', '<', '<='] { continue }
			mut bound := base.clone()
			bound << composite_component(predicate.value, column)!
			if predicate.op in ['>', '<='] { bound = prefix_upper_bound(bound)! }
			if predicate.op in ['>', '>='] {
				if compare_key_bytes(bound, start) > 0 { start = bound.clone() }
			} else if compare_key_bytes(bound, end) < 0 {
				end = bound.clone()
			}
			ranged = true
		}
	}
	return CompositeRange{ index: index.name, keys: index.key_columns, start: start, end: end, equalities: count, ranged: ranged }
}
