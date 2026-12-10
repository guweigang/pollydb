module pollysql

import storage
import vsql

fn (backend PollyBackend) require_history() ! {
	if backend.local != none {
		return error_with_code('commit history requires the pollytree engine', vsql.sqlstate_to_int('0A000'))
	}
}

fn (backend PollyBackend) historical_table(request vsql.TableFunctionRequest, argument_count int) !(vsql.Table, storage.TypedTableSpec) {
	if request.args.len != argument_count || request.args.any(it.is_null || !it.typ.uses_string()) {
		return error_with_code('historical reads require a table name and commit IDs', vsql.sqlstate_to_int('42601'))
	}
	name := vsql.parse_table_function_identifier(request.args[0].string_value(), request.schema)!
	if name.catalog_name != '' && name.catalog_name != 'POLLYDB' {
		return error_with_code('unknown catalog: ${name.catalog_name}', vsql.sqlstate_to_int('3D000'))
	}
	tables := sql_tables(backend.db)!
	for table in tables {
		if table.name.schema_name == name.schema_name && table.name.entity_name == name.entity_name {
			specs, public_names := sql_table_specs(backend.db)!
			for spec in specs {
				if sql_table_name(spec, public_names) == table.name {
					return table, spec
				}
			}
		}
	}
	return error_with_code('historical table does not exist in the current catalog: ${name}',
		vsql.sqlstate_to_int('42P01'))
}

fn history_limit(request vsql.TableFunctionRequest) !int {
	if request.args.len != 2 || request.args.any(it.is_null)
		|| !request.args[0].typ.uses_string() || !request.args[1].typ.uses_int() {
		return error_with_code('POLLY_LOG requires a branch and an integer limit', vsql.sqlstate_to_int('42601'))
	}
	n := request.args[1].int_value()
	if n < 1 || n > max_i32 {
		return error_with_code('POLLY_LOG requires a positive INTEGER limit', vsql.sqlstate_to_int('22023'))
	}
	return int(n)
}

fn (mut backend PollyBackend) describe_history_function(request vsql.TableFunctionRequest) !vsql.TableFunctionPlan {
	backend.require_history()!
	match request.name {
		'POLLY_LOG' {
			_ = history_limit(request)!
			branch := request.args[0].string_value()
			_ = backend.db.branch(branch)!
			return vsql.TableFunctionPlan{
				columns: [
					fts_column('COMMIT_CID', .is_varchar),
					fts_column('PARENT_CID', .is_varchar),
					fts_column('ROOT_CID', .is_varchar),
					fts_column('AUTHOR', .is_varchar),
					fts_column('MESSAGE', .is_varchar),
					fts_column('COMMITTED_AT', .is_bigint),
				]
				detail:  'BRANCH HISTORY ${branch}'
			}
		}
		'POLLY_DIFF' {
			_, spec := backend.historical_table(request, 3)!
			return vsql.TableFunctionPlan{
				columns: [
					fts_column('ROW_KEY_HEX', .is_varchar),
					fts_column('OPERATION', .is_varchar),
				]
				detail:  'SNAPSHOT ROW DIFF ${spec.name()}'
			}
		}
		else {
			table, spec := backend.historical_table(request, 2)!
			commit := request.args[1].string_value()
			_ = backend.db.snapshot_table_reader_for_commit(commit, spec.name())!
			return vsql.TableFunctionPlan{
				columns: table.columns
				detail:  'AS OF COMMIT ${commit}'
			}
		}
	}
}

fn (mut backend PollyBackend) open_history_function(request vsql.TableFunctionRequest) !vsql.ScanCursor {
	backend.require_history()!
	match request.name {
		'POLLY_LOG' {
			limit := history_limit(request)!
			commits := backend.db.branch_log(request.args[0].string_value(), limit)!
			mut rows := []vsql.BackendRow{cap: commits.len}
			for commit in commits {
				parent := commit.parent_cids[0] or { '' }
				rows << vsql.BackendRow{
					key:    commit.cid.bytes()
					values: {
						'COMMIT_CID':   vsql.new_varchar_value(commit.cid)
						'PARENT_CID':   vsql.new_varchar_value(parent)
						'ROOT_CID':     vsql.new_varchar_value(commit.root_cid)
						'AUTHOR':       vsql.new_varchar_value(commit.meta.author)
						'MESSAGE':      vsql.new_varchar_value(commit.meta.message)
						'COMMITTED_AT': vsql.new_bigint_value(commit.meta.timestamp)
					}
				}
			}
			return &SearchResultCursor{ rows: rows }
		}
		'POLLY_DIFF' {
			_, spec := backend.historical_table(request, 3)!
			mut before := backend.db.snapshot_table_reader_for_commit(request.args[1].string_value(),
				spec.name())!
			mut after := backend.db.snapshot_table_reader_for_commit(request.args[2].string_value(),
				spec.name())!
			mut cursor := &CommitDiffCursor{ before: before.scan_cursor(0)!, after: after.scan_cursor(0)! }
			cursor.advance_before()!
			cursor.advance_after()!
			return cursor
		}
		else {
			table, spec := backend.historical_table(request, 2)!
			mut reader := backend.db.snapshot_table_reader_for_commit(request.args[1].string_value(),
				spec.name())!
			return &PollyScanCursor{
				backend: &backend
				table:   table
				spec:    spec
				rows:    reader.scan_cursor(0)!
			}
		}
	}
}

struct CommitDiffCursor {
mut:
	before   storage.BranchRowScanCursor
	after    storage.BranchRowScanCursor
	previous ?storage.TypedSchemaRow
	current  ?storage.TypedSchemaRow
}

fn (mut cursor CommitDiffCursor) advance_before() ! {
	row, found := cursor.before.next_row()!
	cursor.previous = if found { ?storage.TypedSchemaRow(row) } else { none }
}

fn (mut cursor CommitDiffCursor) advance_after() ! {
	row, found := cursor.after.next_row()!
	cursor.current = if found { ?storage.TypedSchemaRow(row) } else { none }
}

fn (mut cursor CommitDiffCursor) next() !(vsql.BackendRow, bool) {
	for {
		old := cursor.previous or { storage.TypedSchemaRow{} }
		new := cursor.current or { storage.TypedSchemaRow{} }
		before_found := cursor.previous != none
		after_found := cursor.current != none
		if !before_found && !after_found {
			return vsql.BackendRow{}, false
		}
		old_key := old.primary_key.hex()
		new_key := new.primary_key.hex()
		if !after_found || (before_found && old_key < new_key) {
			cursor.advance_before()!
			return commit_diff_row(old.primary_key, 'DELETE'), true
		}
		if !before_found || new_key < old_key {
			cursor.advance_after()!
			return commit_diff_row(new.primary_key, 'INSERT'), true
		}
		cursor.advance_before()!
		cursor.advance_after()!
		if old.data.fields() != new.data.fields() {
			return commit_diff_row(new.primary_key, 'UPDATE'), true
		}
	}
	return vsql.BackendRow{}, false
}

fn commit_diff_row(key []u8, operation string) vsql.BackendRow {
	return vsql.BackendRow{
		key:    key
		values: {
			'ROW_KEY_HEX': vsql.new_varchar_value(key.hex())
			'OPERATION':   vsql.new_varchar_value(operation)
		}
	}
}
