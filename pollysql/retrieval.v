module pollysql

import encoding.hex
import query
import storage
import vsql

struct FtsCall {
	spec  storage.TypedTableSpec
	index storage.SchemaIndexDef
	terms []string
	limit int
}

fn (backend PollyBackend) fts_call(request vsql.TableFunctionRequest) !FtsCall {
	if request.name != 'POLLY_FTS' {
		return error_with_code('unknown table function: ${request.name}', vsql.sqlstate_to_int('42883'))
	}
	if request.args.len != 4 || request.args.any(it.is_null)
		|| request.args[..3].any(!it.typ.uses_string()) {
		return error_with_code('POLLY_FTS requires table, index, search terms, and limit', vsql.sqlstate_to_int('42601'))
	}
	if !request.args[3].typ.uses_int() {
		return error_with_code('POLLY_FTS limit must be an integer', vsql.sqlstate_to_int('42804'))
	}
	limit := request.args[3].int_value()
	terms := request.args[2].string_value().to_lower().fields()
	if terms.len == 0 || limit < 1 || limit > max_i32 {
		return error_with_code('POLLY_FTS requires search terms and a positive INTEGER limit', vsql.sqlstate_to_int('22023'))
	}
	table := vsql.parse_table_function_identifier(request.args[0].string_value(), request.schema)!
	if table.catalog_name != '' && table.catalog_name != 'POLLYDB' {
		return error_with_code('unknown catalog: ${table.catalog_name}', vsql.sqlstate_to_int('3D000'))
	}
	spec := backend.spec(vsql.Table{ name: table })!
	wanted := request.args[1].string_value()
	for index in spec.indexes {
		if index.name == wanted && index.is_fts() {
			return FtsCall{ spec: spec, index: index, terms: terms, limit: int(limit) }
		}
	}
	return error_with_code('FTS index ${wanted} not found on ${table}', vsql.sqlstate_to_int('42704'))
}

fn (mut backend PollyBackend) describe_table_function(request vsql.TableFunctionRequest) !vsql.TableFunctionPlan {
	if request.name == 'DEREF' || (request.name == 'POLLY_HISTORY' && request.args.len == 2) {
		return backend.describe_row_function(expand_ref(request)!)
	}
	if request.name in repository_functions {
		return backend.describe_repository_function(request.name)
	}
	if request.name in ['POLLY_BRANCHES', 'POLLY_MERGE_PREVIEW', 'POLLY_MERGE_CONFLICTS'] {
		return backend.describe_branch_function(request.name)
	}
	if request.name in ['POLLY_ROW_AT', 'POLLY_HISTORY', 'POLLY_DESCENDANTS'] {
		return backend.describe_row_function(request)!
	}
	if request.name in ['POLLY_LOG', 'POLLY_DIFF', '$POLLY_SNAPSHOT'] {
		return backend.describe_history_function(request)
	}
	if request.name in ['POLLY_VECTOR', 'POLLY_HYBRID'] {
		return backend.describe_vector_function(request)
	}
	call := backend.fts_call(request)!
	indexed := backend.read_only && storage.fts_snapshot_index_ready(backend.root_dir, call.spec,
		call.index, backend.branch, backend.read_head)!
	strategy := if indexed { 'FTS INDEX' } else { 'FTS SNAPSHOT SCAN' }
	mut columns := [
		fts_column('ROW_KEY_HEX', .is_varchar),
		fts_column('SCORE', .is_double_precision),
		fts_column('SNIPPET', .is_varchar),
	]
	columns << search_key_columns(call.spec)
	return vsql.TableFunctionPlan{
		columns: columns
		detail:  '${strategy} ${call.index.name} ON ${call.spec.name()}'
	}
}

fn fts_column(name string, typ vsql.SQLType) vsql.Column {
	return vsql.Column{
		name:     vsql.Identifier{ sub_entity_name: name }
		typ:      vsql.Type{ typ: typ }
		not_null: true
	}
}

fn (mut backend PollyBackend) open_table_function(request vsql.TableFunctionRequest) !vsql.ScanCursor {
	if request.name == 'DEREF' || (request.name == 'POLLY_HISTORY' && request.args.len == 2) {
		return backend.open_row_function(expand_ref(request)!)
	}
	if request.name in repository_functions {
		return backend.open_repository_function(request)
	}
	if request.name in ['POLLY_BRANCHES', 'POLLY_MERGE_PREVIEW', 'POLLY_MERGE_CONFLICTS'] {
		return backend.open_branch_function(request)
	}
	if request.name in ['POLLY_ROW_AT', 'POLLY_HISTORY', 'POLLY_DESCENDANTS'] {
		return backend.open_row_function(request)!
	}
	if request.name in ['POLLY_LOG', 'POLLY_DIFF', '$POLLY_SNAPSHOT'] {
		return backend.open_history_function(request)
	}
	if request.name in ['POLLY_VECTOR', 'POLLY_HYBRID'] {
		return backend.open_vector_function(request)
	}
	call := backend.fts_call(request)!
	mut hits := []storage.FtsSidecarHit{}
	mut rows := []storage.TypedSchemaRow{}
	if backend.read_only {
		if backend.read_head == '' {
			return &SearchResultCursor{}
		}
		indexed_hits, indexed := storage.fts_query_indexed_snapshot(backend.root_dir, call.spec,
			call.index, backend.branch, backend.read_head, call.terms, call.limit)!
		session := backend.db.begin_session(storage.SessionOptions{
			branch_name: backend.branch
			commit_cid:  backend.read_head
		})!
		if indexed {
			hits = indexed_hits.clone()
			keys := hits.map(hex.decode(it.row_pk_hex)!)
			rows = session.get_rows_projected(mut backend.db, call.spec.name(), keys, []string{})!
		} else {
			rows = session.scan_table(mut backend.db, call.spec.name(), 0)!
		}
		if !indexed {
			hits = storage.fts_query_snapshot_rows(&backend.db, call.spec, call.index, rows,
				call.terms, call.limit)!
		}
	} else {
		rows = backend.tx.scan_table(call.spec.name(), 0)!
		hits = storage.fts_query_snapshot_rows(&backend.db, call.spec, call.index, rows,
			call.terms, call.limit)!
	}
	mut by_key := map[string]storage.TypedSchemaRow{}
	for row in rows {
		by_key[row.primary_key.hex()] = row
	}
	mut result := []vsql.BackendRow{cap: hits.len}
	for hit in hits {
		row := by_key[hit.row_pk_hex] or { return error('FTS result is absent from its snapshot') }
		text := storage.fts_sidecar_document_text(&backend.db, call.spec.table, row, call.index)!
		mut values := {
			'ROW_KEY_HEX': vsql.new_varchar_value(hit.row_pk_hex)
			'SCORE':       vsql.new_double_precision_value(-hit.score)
			'SNIPPET':     vsql.new_varchar_value(query.general_fts_snippet(text, call.terms))
		}
		backend.add_search_keys(call.spec, row.data, mut values)!
		result << vsql.BackendRow{ key: row.primary_key, values: values }
	}
	return &SearchResultCursor{ rows: result }
}

struct SearchResultCursor {
	rows []vsql.BackendRow
mut:
	next_index int
}

fn (mut cursor SearchResultCursor) next() !(vsql.BackendRow, bool) {
	if cursor.next_index == cursor.rows.len {
		return vsql.BackendRow{}, false
	}
	row := cursor.rows[cursor.next_index]
	cursor.next_index++
	return row, true
}

fn search_key_columns(spec storage.TypedTableSpec) []vsql.Column {
	mut columns := []vsql.Column{}
	labels := sql_column_names(spec)
	for i, column in spec.table.columns {
		if column.name in spec.table.primary_key {
			columns << vsql.Column{
				name:     vsql.Identifier{ sub_entity_name: 'KEY_${labels[i]}' }
				typ:      column.sql_type()
				not_null: true
			}
		}
	}
	return columns
}

fn (backend PollyBackend) add_search_keys(spec storage.TypedTableSpec, row storage.TypedRowData, mut values map[string]vsql.Value) ! {
	labels := sql_column_names(spec)
	for i, column in spec.table.columns {
		if column.name in spec.table.primary_key {
			values['KEY_${labels[i]}'] = backend.sql_value(row.get(column.name)!, column)!
		}
	}
}
