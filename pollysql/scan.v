module pollysql

import storage
import vsql

interface PollyRowScan {
mut:
	next_row() !(storage.TypedSchemaRow, bool)
}

struct PollyScanCursor {
	columns []string
	backend &PollyBackend
	table   vsql.Table
	spec    storage.TypedTableSpec
mut:
	rows PollyRowScan
}

fn (mut backend PollyBackend) open_scan(table vsql.Table, request vsql.ScanRequest) !vsql.ScanCursor {
	spec := backend.spec(table)!
	rows, columns := backend.open_row_scan(table, spec, request)!
	return &PollyScanCursor{
		columns: columns
		backend: backend
		table:   table
		spec:    spec
		rows:    rows
	}
}

fn (mut cursor PollyScanCursor) next() !(vsql.BackendRow, bool) {
	row, found := cursor.rows.next_row()!
	if !found {
		return vsql.BackendRow{}, false
	}
	return cursor.backend.scan_row(cursor.table, cursor.spec, row, cursor.columns)!, true
}

fn (backend PollyBackend) backend_row(table vsql.Table, spec storage.TypedTableSpec, row storage.TypedSchemaRow) !vsql.BackendRow {
	return backend.scan_row(table, spec, row, [])
}

fn (backend PollyBackend) scan_row(table vsql.Table, spec storage.TypedTableSpec, row storage.TypedSchemaRow, columns []string) !vsql.BackendRow {
	mut values := map[string]vsql.Value{}
	for index, column in spec.table.columns {
		name := table.columns[index].name.sub_entity_name
		if columns.len > 0 && name !in columns { continue }
		values[name] = backend.sql_value(row.data.get(column.name)!, column)!
	}
	return vsql.BackendRow{ key: row.primary_key, values: values }
}

fn (mut backend PollyBackend) open_row_scan(table vsql.Table, spec storage.TypedTableSpec, request vsql.ScanRequest) !(PollyRowScan, []string) {
	if selector := request.selector {
		if index := backend.markdown_index(spec, selector) {
			mut reader := backend.db.snapshot_index_reader_for_commit(backend.read_head,
				spec.name(), index.name)!
			value := if selector.value.typ.uses_int() {
				storage.ColumnValue(selector.value.int_value())
			} else {
				storage.ColumnValue(selector.value.string_value())
			}
			rows := if selector.prefix {
				reader.find_rows_prefix(value, 0)!
			} else {
				reader.find_rows(value, 0)!
			}
			mut seen := map[string]bool{}
			mut unique := []storage.TypedSchemaRow{cap: rows.len}
			for row in rows {
				key := row.primary_key.bytestr()
				if key !in seen {
					unique << row
					seen[key] = true
				}
			}
			return &MaterializedRowScan{ rows: unique }, []string{}
		}
	}
	if chosen := backend.execution_index_scan(spec, request) {
		req := chosen.batch
		cursor := if backend.read_only {
			// Reuse the statement catalog and pin the reader to the same commit
			// whose index readiness and coverage were checked above.
			session := storage.DatabaseSession{ ...backend.read_session, commit_cid: backend.read_head }
			reader := session.index_reader(mut backend.db, spec.name(), chosen.index.name)!
			reader.batch_cursor(req)!
		} else {
			backend.tx.index_batch_cursor(spec.name(), chosen.index.name, req)!
		}
		return &BatchedIndexScan{ cursor: cursor, size: if request.batch_hint > 0 && request.batch_hint < 64 { request.batch_hint } else { 64 } }, request.columns
	}
	if request.order.len > 0 {
		return error('ordered index scan no longer available')
	}
	// A table scan can only apply the hint before SQL filtering if there is no predicate.
	limit := if request.equality == none { request.limit } else { 0 }
	mut columns := []string{}
	mut native := []string{}
	if request.columns.len > 0 {
		for i, column in spec.table.columns {
			name := table.columns[i].name.sub_entity_name
			// Preserve errors from external references and SQL conversions
			// even when those columns are omitted from the SELECT list.
			if name in request.columns || column.typ in [.markdown_, .blob_]
				|| column.sql_fixed_kind != .none || column.sql_temporal_kind != .none {
				columns << name
				native << column.name
			}
		}
	}
	if key := primary_scan_key(spec, request) {
		return backend.primary_read(spec, key, native)!, columns
	}
	if backend.read_only {
		mut reader := backend.read_session.table_reader(mut backend.db, spec.name())!
		mut cursor := reader.scan_cursor(limit)!
		if native.len > 0 { cursor.project(native)! }
		return cursor, columns
	}
	mut cursor := backend.tx.table_cursor(spec.name(), []u8{}, limit)!
	if native.len > 0 { cursor.project(native)! }
	return cursor, columns
}

fn (mut backend PollyBackend) describe_scan(table vsql.Table, request vsql.ScanRequest) !string {
	if selector := request.selector {
		spec := backend.spec(table)!
		if index := backend.markdown_index(spec, selector) {
			return 'MARKDOWN INDEX ${index.name}'
		}
	}
	if request.equalities.len > 0 || request.ranges.len > 0 {
		spec := backend.spec(table)!
		if chosen := backend.sql_index_scan(spec, request) {
			return chosen.note + chosen.cost_note()
		}
		if _ := primary_scan_key(spec, request) {
			root := if backend.read_only {
				backend.db.snapshot_table_reader_for_commit(backend.read_head, spec.name())!.root_cid
			} else {
				backend.tx.transaction().current_tree().root.cid
			}
			if backend.primary_proof.matches(root, spec.table) { return 'PRIMARY KEY LOOKUP' }
		}
	}
	return ''
}

fn (mut backend PollyBackend) markdown_index(spec storage.TypedTableSpec, selector vsql.ScanSelector) ?storage.SchemaIndexDef {
	if !backend.read_only || backend.local != none {
		return none
	}
	columns := sql_column_names(spec)
	position := columns.index(selector.column)
	if position < 0 || spec.table.columns[position].typ != .markdown_ {
		return none
	}
	column := spec.table.columns[position].name
	value_type := if selector.value.typ.uses_int() {
		storage.ColumnType.i64_
	} else {
		storage.ColumnType.string_
	}
	for index in spec.indexes {
		if index.column != column || index.is_fts() {
			continue
		}
		field := index.field_selector_meta() or { continue }
		if field.plugin_name == 'markdown' && field.selector == selector.selector && field.value_type == value_type {
			ready := backend.db.sql_equality_index_at_commit(spec, index, backend.read_head) or { false }
			if ready {
				return index
			}
		}
	}
	return none
}

struct BatchedIndexScan {
mut:
	cursor storage.IndexBatchCursor
	size   int
	rows   []storage.TypedSchemaRow
	pos    int
}

fn (mut scan BatchedIndexScan) next_row() !(storage.TypedSchemaRow, bool) {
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

struct MaterializedRowScan {
	rows []storage.TypedSchemaRow
mut:
	next_index int
}

fn (mut cursor MaterializedRowScan) next_row() !(storage.TypedSchemaRow, bool) {
	if cursor.next_index == cursor.rows.len {
		return storage.TypedSchemaRow{}, false
	}
	row := cursor.rows[cursor.next_index]
	cursor.next_index++
	return row, true
}
