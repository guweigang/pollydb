module pollysql

import storage
import vsql

struct CompositeSqlLookup {
	index   storage.SchemaIndexDef
	bounds  storage.CompositeRange
	reverse bool
}

fn (mut backend PollyBackend) composite_sql_index(spec storage.TypedTableSpec, request vsql.ScanRequest) ?CompositeSqlLookup {
	if backend.local != none || request.equalities.len == 0 || !spec.indexes.any(it.is_composite()) {
		return none
	}
	labels := sql_column_names(spec)
	mut predicates := []storage.IndexRangePredicate{}
	for equality in request.equalities {
		i := labels.index(equality.column)
		if i >= 0 && spec.table.columns[i].typ == .i64_ {
			predicates << storage.IndexRangePredicate{ column: spec.table.columns[i].name, op: 'eq', value: equality.value.int_value() }
		}
	}
	for bound in request.ranges {
		i := labels.index(bound.column)
		if i >= 0 && spec.table.columns[i].typ == .i64_ {
			predicates << storage.IndexRangePredicate{ column: spec.table.columns[i].name, op: bound.op, value: bound.value.int_value() }
		}
	}
	mut best := CompositeSqlLookup{}
	mut score := 0
	for index in spec.indexes {
		if !index.is_composite() { continue }
		bounds := index.composite_range(spec.table, predicates) or { continue }
		rank := bounds.equalities * 2 + int(bounds.ranged)
		if rank <= score { continue }
		reverse := composite_order(spec, labels, index, bounds, request) or { continue }
		if backend.sql_index_ready(spec, index) {
			best = CompositeSqlLookup{index, bounds, reverse}
			score = rank
		}
	}
	if score == 0 { return none }
	return best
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
