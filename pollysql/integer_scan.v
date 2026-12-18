module pollysql

import storage
import vsql

struct SqlIndexScan {
	index storage.SchemaIndexDef
	batch storage.IndexBatchRequest
	note  string
	rank int
	entries int = -1
	base_lookups int
}

fn (mut backend PollyBackend) sql_index_ready(spec storage.TypedTableSpec, index storage.SchemaIndexDef) bool {
	if backend.read_only {
		return backend.db.sql_equality_index_at_commit(spec, index, backend.read_head) or { false }
	}
	return backend.tx.equality_index_ready(mut backend.db, spec, index) or { false }
}

struct OrderedIndexChoice {
	head string
	table string
	scan SqlIndexScan
}

fn (choice OrderedIndexChoice) description() string {
	if choice.scan.note == '' { return '' }
	direction := if choice.scan.batch.reverse { 'DESC' } else { 'ASC' }
	return '${choice.scan.note} ORDERED ${direction}${choice.scan.cost_note()}'
}

fn (mut backend PollyBackend) plan_ordered_scan(table vsql.Table, request vsql.ScanRequest) !vsql.OrderedScanChoice {
	spec := backend.spec(table)!
	if chosen := backend.sql_index_scan(spec, request) {
		return OrderedIndexChoice{backend.read_head, spec.name(), chosen}
	}
	return OrderedIndexChoice{}
}

fn (mut backend PollyBackend) execution_index_scan(spec storage.TypedTableSpec, request vsql.ScanRequest) ?SqlIndexScan {
	// A transaction may have changed after planning. Recheck mutable views
	// and use the pinned choice only for this read-only statement.
	if backend.read_only && backend.read_head != '' && request.order.len > 0 {
		if plan := request.ordered_plan {
			if plan is OrderedIndexChoice && plan.head == backend.read_head && plan.table == spec.name() {
				return plan.scan
			}
		}
	}
	return backend.sql_index_scan(spec, request)
}

fn (mut backend PollyBackend) sql_index_scan(spec storage.TypedTableSpec, request vsql.ScanRequest) ?SqlIndexScan {
	if backend.local != none || spec.indexes.len == 0 || (request.order.len == 0 && request.equalities.len == 0 && request.ranges.len == 0) {
		return none
	}
	labels := sql_column_names(spec)
	names := spec.table.columns.map(it.name)
	mut candidates := []SqlIndexScan{}
	if request.equalities.len > 0 && spec.indexes.any(it.is_composite()) {
		backend.add_composite_scans(spec, labels, request, mut candidates)
	}
	for index in spec.indexes {
		if index.is_composite() || index.is_json_path() || index.is_field_selector() || index.is_fts() || index.is_embedding() {
			continue
		}
		pos := names.index(index.column)
		if pos < 0 || pos >= labels.len || spec.table.columns[pos].typ != .i64_ { continue }
		column := spec.table.columns[pos]
		name := labels[pos]
		if request.order.any(it.column != name) { continue }
		reverse := request.order.len > 0 && request.order[0].desc
		batch := integer_bounds(request, name, reverse) or { continue }
		score := match batch.op {
			'eq' { 3 }
			'between' { 2 }
			else { 1 }
		}
		if !backend.sql_index_ready(spec, index) { continue }
		if batch.op == 'ordered' && column.nullable {
			if request.order[0].nulls_first == reverse { continue }
			complete := if backend.read_only {
				backend.db.sql_index_covers_all_rows(spec, index, backend.read_head) or { false }
			} else {
				backend.tx.sql_index_covers_all_rows(spec, index) or { false }
			}
			if !complete { continue }
		}
		kind := match batch.op {
			'eq' { 'EQUALITY' }
			'between' { 'RANGE' }
			else { 'FULL' }
		}
		candidates << SqlIndexScan{
			index: index
			batch: batch
			note: '${kind} INDEX ${index.name}'
			rank: score
		}
	}
	if candidates.len > 0 && request.columns.len > 0 {
		mut columns := []string{}
		for name in request.columns {
			pos := labels.index(name)
			if pos < 0 || pos >= names.len { return none }
			columns << names[pos]
		}
		for mut candidate in candidates {
			candidate = SqlIndexScan{ ...candidate, batch: storage.IndexBatchRequest{ ...candidate.batch, columns: columns } }
		}
	}
	return backend.choose_sql_scan(spec, candidates)
}

// Integer keys are discrete. Normalize strict endpoints into the inclusive
// storage range, guarding the extremes before adding or subtracting one.
fn integer_bounds(request vsql.ScanRequest, name string, reverse bool) ?storage.IndexBatchRequest {
	for eq in request.equalities {
		if eq.column == name {
			return storage.IndexBatchRequest{ op: 'eq', value: eq.value.int_value(), reverse: reverse }
		}
	}
	mut low := i64(min_i64)
	mut high := i64(max_i64)
	mut bounded := false
	for bound in request.ranges {
		if bound.column != name { continue }
		n := bound.value.int_value()
		bounded = true
		if (bound.op == '>' && n == max_i64) || (bound.op == '<' && n == min_i64) {
			low, high = 1, 0
			break
		}
		match bound.op {
			'>' {
				if n >= low { low = n + 1 }
			}
			'>=' {
				if n > low { low = n }
			}
			'<' {
				if n <= high { high = n - 1 }
			}
			'<=' {
				if n < high { high = n }
			}
			else { return none }
		}
	}
	if bounded {
		return storage.IndexBatchRequest{ op: 'between', value: low, second: high, reverse: reverse }
	}
	if request.order.len == 0 { return none }
	return storage.IndexBatchRequest{ op: 'ordered', reverse: reverse }
}
