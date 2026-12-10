module pollysql

import json2
import math
import storage
import vsql

struct VectorCall {
	spec   storage.TypedTableSpec
	column string
	vector []f32
	limit  int
	fts    ?vsql.TableFunctionRequest
}

fn (backend PollyBackend) vector_call(request vsql.TableFunctionRequest) !VectorCall {
	if backend.local != none {
		return error_with_code('stored vectors require the pollytree engine', vsql.sqlstate_to_int('0A000'))
	}
	hybrid := request.name == 'POLLY_HYBRID'
	size := if hybrid { 5 } else { 4 }
	if request.args.len != size || request.args.any(it.is_null)
		|| request.args[..size - 1].any(!it.typ.uses_string())
		|| !request.args[size - 1].typ.uses_int() {
		return error_with_code('${request.name} requires names, a JSON vector and a positive INTEGER limit',
			vsql.sqlstate_to_int('42601'))
	}
	limit := request.args[size - 1].int_value()
	if limit < 1 || limit > max_i32 {
		return error_with_code('search limit must be a positive INTEGER', vsql.sqlstate_to_int('22023'))
	}
	vector := json2.decode[[]f32](request.args[size - 2].string_value()) or {
		return error_with_code('invalid JSON search vector: ${err.msg()}', vsql.sqlstate_to_int('22023'))
	}
	if vector.len == 0 || !vector.any(it != 0.0)
		|| vector.any(math.is_nan(f64(it)) || math.is_inf(f64(it), 0)) {
		return error_with_code('search vector requires finite coordinates and nonzero magnitude',
			vsql.sqlstate_to_int('22023'))
	}
	if hybrid {
		fts_request := vsql.TableFunctionRequest{
			name:   'POLLY_FTS'
			schema: request.schema
			args:   [request.args[0], request.args[1], request.args[2], request.args[4]]
		}
		fts := backend.fts_call(fts_request)!
		return VectorCall{ spec: fts.spec, column: fts.index.column, vector: vector, limit: int(limit), fts: fts_request }
	}
	table := vsql.parse_table_function_identifier(request.args[0].string_value(), request.schema)!
	if table.catalog_name != '' && table.catalog_name != 'POLLYDB' {
		return error_with_code('unknown catalog: ${table.catalog_name}', vsql.sqlstate_to_int('3D000'))
	}
	spec := backend.spec(vsql.Table{ name: table })!
	label := request.args[1].string_value()
	labels := sql_column_names(spec)
	mut position := labels.index(label)
	if position < 0 {
		position = labels.index(label.to_upper())
	}
	if position < 0 {
		return error_with_code('unknown vector source column: ${label}', vsql.sqlstate_to_int('42703'))
	}
	return VectorCall{
		spec:   spec
		column: spec.table.columns[position].name
		vector: vector
		limit:  int(limit)
	}
}

fn (mut backend PollyBackend) describe_vector_function(request vsql.TableFunctionRequest) !vsql.TableFunctionPlan {
	call := backend.vector_call(request)!
	mut columns := [
		fts_column('ROW_KEY_HEX', .is_varchar),
		fts_column('SCORE', .is_double_precision),
		fts_column('SNIPPET', .is_varchar),
	]
	mut detail := 'VECTOR SNAPSHOT SCAN'
	if fts := call.fts {
		fts_plan := backend.describe_table_function(fts)!
		detail += ' WITH ${fts_plan.detail}'
	} else {
		columns << fts_column('TARGET_ID', .is_varchar)
		columns << fts_column('ANCHOR', .is_varchar)
	}
	columns << search_key_columns(call.spec)
	return vsql.TableFunctionPlan{ columns: columns, detail: detail }
}

fn (mut backend PollyBackend) open_vector_function(request vsql.TableFunctionRequest) !vsql.ScanCursor {
	call := backend.vector_call(request)!
	if !backend.read_only {
		return error_with_code('stored vectors are queried outside an explicit write transaction',
			vsql.sqlstate_to_int('0A000'))
	}
	if backend.read_head == '' {
		return &SearchResultCursor{}
	}
	session := backend.db.begin_session(storage.SessionOptions{ branch_name: backend.branch, commit_cid: backend.read_head })!
	hits := backend.db.search_vector_snapshot(session, call.spec.name(), call.column, call.vector, call.limit)!
	mut vector_rows := []vsql.BackendRow{cap: hits.len}
	for hit in hits {
		row := session.get_row(mut backend.db, call.spec.name(), hit.primary_key)!
		mut data := {
			'ROW_KEY_HEX': vsql.new_varchar_value(hit.primary_key.hex())
			'SCORE':       vsql.new_double_precision_value(hit.score)
			'SNIPPET':     vsql.new_varchar_value(hit.text)
			'TARGET_ID':   vsql.new_varchar_value(hit.target_id)
			'ANCHOR':      vsql.new_varchar_value(hit.anchor)
		}
		backend.add_search_keys(call.spec, row.data, mut data)!
		vector_rows << vsql.BackendRow{ key: hit.primary_key, values: data }
	}
	if full_text := call.fts {
		mut cursor := backend.open_table_function(full_text)!
		mut lexical := []vsql.BackendRow{}
		for {
			row, found := cursor.next()!
			if !found {
				break
			}
			lexical << row
		}
		return &SearchResultCursor{ rows: hybrid_ranked_rows(lexical, vector_rows, call.limit) }
	}
	return &SearchResultCursor{ rows: vector_rows }
}

fn hybrid_ranked_rows(lexical []vsql.BackendRow, semantic []vsql.BackendRow, limit int) []vsql.BackendRow {
	mut row_by_key := map[string]vsql.BackendRow{}
	mut scores := map[string]f64{}
	for ranking in [lexical, semantic] {
		mut seen := map[string]bool{}
		for row in ranking {
			key := row.key.hex()
			if key in seen {
				continue
			}
			seen[key] = true
			scores[key] += 1.0 / f64(60 + seen.len)
			if key !in row_by_key {
				row_by_key[key] = row
			}
		}
	}
	mut combined := []vsql.BackendRow{cap: row_by_key.len}
	for key, row in row_by_key {
		mut values := row.values.clone()
		values['SCORE'] = vsql.new_double_precision_value(scores[key])
		combined << vsql.BackendRow{ ...row, values: values }
	}
	combined.sort_with_compare(fn (left &vsql.BackendRow, right &vsql.BackendRow) int {
		a := left.values['SCORE'].f64_value()
		b := right.values['SCORE'].f64_value()
		if a != b {
			return if a > b { -1 } else { 1 }
		}
		a_key := left.key.hex()
		b_key := right.key.hex()
		return if a_key < b_key {
			-1
		} else if a_key > b_key {
			1
		} else {
			0
		}
	})
	return if combined.len > limit { combined[..limit].clone() } else { combined }
}
