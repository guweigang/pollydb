module pollysql

import storage
import vsql

interface PollyRowScan {
mut:
	next_row() !(storage.TypedSchemaRow, bool)
}

struct PollyScanCursor {
	backend &PollyBackend
	table   vsql.Table
	spec    storage.TypedTableSpec
mut:
	rows PollyRowScan
}

fn (mut backend PollyBackend) open_scan(table vsql.Table, request vsql.ScanRequest) !vsql.ScanCursor {
	spec := backend.spec(table)!
	rows := backend.open_row_scan(table, spec, request)!
	return &PollyScanCursor{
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
	return cursor.backend.backend_row(cursor.table, cursor.spec, row)!, true
}

fn (backend PollyBackend) backend_row(table vsql.Table, spec storage.TypedTableSpec, row storage.TypedSchemaRow) !vsql.BackendRow {
	mut values := map[string]vsql.Value{}
	for index, column in spec.table.columns {
		values[table.columns[index].name.sub_entity_name] = backend.sql_value(row.data.get(column.name)!, column)!
	}
	return vsql.BackendRow{ key: row.primary_key, values: values }
}

fn (mut backend PollyBackend) open_row_scan(table vsql.Table, spec storage.TypedTableSpec, request vsql.ScanRequest) !PollyRowScan {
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
			return &SelectorRowScan{ rows: unique }
		}
	}
	if chosen := backend.composite_sql_index(spec, request.equalities) {
		mut reader := backend.db.snapshot_index_reader_for_commit(backend.read_head,
			spec.name(), chosen.index.name)!
		return &SelectorRowScan{ rows: reader.find_rows(chosen.value, 0)! }
	}
	if filter := request.equality {
		for index, column in table.columns {
			if column.name.sub_entity_name != filter.column {
				continue
			}
			source := spec.table.columns[index]
			if source.typ == .i64_ {
				for index_def in spec.indexes {
					if index_def.column != source.name || index_def.is_composite() || index_def.is_json_path()
						|| index_def.is_field_selector() || index_def.is_fts() || index_def.is_embedding() {
						continue
					}
					value := storage.ColumnValue(filter.value.int_value())
					if backend.read_only {
						if !backend.read_session.equality_index_ready(mut backend.db, spec, index_def)! {
							continue
						}
						mut reader := backend.read_session.index_reader(mut backend.db, spec.name(), index_def.name)!
						return reader.equality_cursor(value, request.limit)!
					}
					if backend.local == none && backend.tx.equality_index_ready(mut backend.db, spec, index_def)! {
						return backend.tx.equality_index_cursor(spec.name(), index_def.name, value, request.limit)!
					}
				}
			}
			break
		}
	}
	// A table scan can only apply the hint before SQL filtering if there is no predicate.
	limit := if request.equality == none { request.limit } else { 0 }
	if backend.read_only {
		mut reader := backend.read_session.table_reader(mut backend.db, spec.name())!
		return reader.scan_cursor(limit)!
	}
	return backend.tx.table_cursor(spec.name(), []u8{}, limit)!
}

fn (mut backend PollyBackend) describe_scan(table vsql.Table, request vsql.ScanRequest) !string {
	if selector := request.selector {
		spec := backend.spec(table)!
		if index := backend.markdown_index(spec, selector) {
			return 'MARKDOWN INDEX ${index.name}'
		}
	}
	if request.equalities.len > 1 {
		spec := backend.spec(table)!
		if chosen := backend.composite_sql_index(spec, request.equalities) {
			return 'COMPOSITE INDEX ${chosen.index.name}'
		}
	}
	return ''
}

struct CompositeSqlLookup {
	index storage.SchemaIndexDef
	value storage.ColumnValue
}

fn (mut backend PollyBackend) composite_sql_index(spec storage.TypedTableSpec, equalities []vsql.ScanEquality) ?CompositeSqlLookup {
	if !backend.read_only || equalities.len < 2 {
		return none
	}
	labels := sql_column_names(spec)
	mut values := storage.TypedRowData.new()
	for equality in equalities {
		i := labels.index(equality.column)
		if i >= 0 && spec.table.columns[i].typ == .i64_ {
			values.set(spec.table.columns[i].name, equality.value.int_value())
		}
	}
	for index in spec.indexes {
		if !index.is_composite() || !index.key_columns.all(values.has(it)) {
			continue
		}
		ready := backend.db.sql_equality_index_at_commit(spec, index, backend.read_head) or { false }
		if ready {
			key := index.composite_index_value(spec.table, values) or { return none }
			return CompositeSqlLookup{ index: index, value: key }
		}
	}
	return none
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

struct SelectorRowScan {
	rows []storage.TypedSchemaRow
mut:
	next_index int
}

fn (mut cursor SelectorRowScan) next_row() !(storage.TypedSchemaRow, bool) {
	if cursor.next_index == cursor.rows.len {
		return storage.TypedSchemaRow{}, false
	}
	row := cursor.rows[cursor.next_index]
	cursor.next_index++
	return row, true
}
