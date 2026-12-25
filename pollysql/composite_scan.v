module pollysql

import storage
import vsql

fn (mut backend PollyBackend) add_composite_scans(spec storage.TypedTableSpec, labels []string, request vsql.ScanRequest, mut candidates []SqlIndexScan) {
	mut predicates := []storage.IndexRangePredicate{}
	for equality in request.equalities {
		i := labels.index(equality.column)
		if i < 0 {
			continue
		}
		col := spec.table.columns[i]
		if col.typ == .i64_ {
			predicates << storage.IndexRangePredicate{ column: col.name, op: 'eq', value: equality.value.int_value() }
		} else if col.typ == .string_ && !col.fixed_characters
			&& col.sql_temporal_kind == .none && col.sql_fixed_kind == .none
			&& equality.value.typ.typ in [.is_varchar, .is_character] {
			predicates << storage.IndexRangePredicate{ column: col.name, op: 'eq', value: equality.value.string_value() }
		}
	}
	for bound in request.ranges {
		i := labels.index(bound.column)
		if i >= 0 && spec.table.columns[i].typ == .i64_ {
			predicates << storage.IndexRangePredicate{ column: spec.table.columns[i].name, op: bound.op, value: bound.value.int_value() }
		}
	}
	for index in spec.indexes {
		if !index.is_composite() { continue }
		bounds := index.composite_range(spec.table, predicates) or { continue }
		rank := bounds.equalities * 2 + int(bounds.ranged)
		reverse := composite_order(spec, labels, index, bounds, request) or { continue }
		if backend.sql_index_ready(spec, index) {
			candidates << SqlIndexScan{
				index: index
				batch: storage.IndexBatchRequest{ op: 'composite', composite: bounds, reverse: reverse }
				note: 'COMPOSITE INDEX ${index.name}'
				rank: 3 + rank
			}
		}
	}
}

// Equality keys are constant. Remaining sort keys must follow the physical
// tuple without gaps, with one direction for the entire cursor.
fn composite_order(spec storage.TypedTableSpec, labels []string, index storage.SchemaIndexDef, bounds storage.CompositeRange, request vsql.ScanRequest) ?bool {
	mut pos := bounds.equalities
	mut reverse := false
	for key in request.order {
		i := labels.index(key.column)
		if i < 0 || spec.table.columns[i].typ != .i64_ { return none }
		column := spec.table.columns[i]
		if column.name in index.key_columns[..pos] { continue }
		if pos >= index.key_columns.len || index.key_columns[pos] != column.name { return none }
		if pos > bounds.equalities && key.desc != reverse { return none }
		// The tuple codec puts NULL before all integers. A comparison
		// eliminates NULL before the ordering is observed.
		if column.nullable && key.nulls_first == key.desc && !request.ranges.any(it.column == key.column) {
			return none
		}
		reverse = key.desc
		pos++
	}
	return reverse
}
