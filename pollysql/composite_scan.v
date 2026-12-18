module pollysql

import storage
import vsql

struct CompositeSqlLookup {
	index  storage.SchemaIndexDef
	bounds storage.CompositeRange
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
		ready := if backend.read_only {
			backend.db.sql_equality_index_at_commit(spec, index, backend.read_head) or { false }
		} else {
			backend.tx.equality_index_ready(mut backend.db, spec, index) or { false }
		}
		if ready {
			best = CompositeSqlLookup{index, bounds}
			score = rank
		}
	}
	if score == 0 { return none }
	return best
}

struct CompositeRowScan {
mut:
	cursor storage.IndexBatchCursor
	size   int
	rows   []storage.TypedSchemaRow
	pos    int
}

fn (mut scan CompositeRowScan) next_row() !(storage.TypedSchemaRow, bool) {
	if scan.pos == scan.rows.len {
		scan.rows = scan.cursor.next_batch(scan.size)!
		if scan.rows.len == 0 { return storage.TypedSchemaRow{}, false }
		scan.pos = 0
		// Grow only if residual predicates or OFFSET require more candidates.
		if scan.size < 64 { scan.size = if scan.size > 32 { 64 } else { scan.size * 2 } }
	}
	row := scan.rows[scan.pos]
	scan.pos++
	return row, true
}
