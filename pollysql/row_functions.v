module pollysql

import encoding.hex
import storage
import vsql

struct RowCall {
	table  vsql.Table
	spec   storage.TypedTableSpec
	ref    storage.RowReference
	parent string
	root   string
	limit  int
}

fn (backend PollyBackend) row_call(request vsql.TableFunctionRequest) !RowCall {
	backend.require_history()!
	args := request.args
	walk := request.name == 'POLLY_DESCENDANTS'
	n := if walk {
		5
	} else if request.name == 'POLLY_HISTORY' {
		4
	} else {
		3
	}
	if args.len != n || args.any(it.is_null) || !args[1].typ.uses_string() {
		return error('invalid arguments for ${request.name}')
	}
	pos := if walk { 3 } else { 2 }
	table, spec := backend.historical_table(vsql.TableFunctionRequest{ ...request, args: [
		args[0],
		args[pos],
	] }, 2)!
	cid := args[pos].string_value()
	if cid == '' { return error('expected a commit ID') }
	mut limit := 0
	if n > 3 {
		maximum := if walk { 64 } else { 1000 }
		if !args.last().typ.uses_int() || args.last().int_value() < 1 || args.last().int_value() > maximum {
			return error('expected limit between 1 and ${maximum}')
		}
		limit = int(args.last().int_value())
	}
	if !walk {
		key := hex.decode(args[1].string_value())!
		return RowCall{ table: table, spec: spec, ref: storage.RowReference{spec.name(), key, cid}, limit: limit }
	}
	if spec.table.primary_key.len != 1 { return error('expected a single primary key') }
	name := args[1].string_value().to_upper()
	pk := spec.table.primary_key[0]
	mut parent := ''
	mut integer := false
	mut pk_integer := false
	for i, col in table.columns {
		native := spec.table.columns[i].name
		if native == pk {
			pk_integer = col.typ.uses_int()
			if !pk_integer && !col.typ.uses_string() { return error('unsupported key type') }
		}
		if col.name.sub_entity_name == name {
			parent = native
			integer = col.typ.uses_int()
			if !integer && !col.typ.uses_string() { return error('unsupported parent type') }
		}
	}
	if parent == '' || parent == pk || integer != pk_integer || (integer && !args[2].typ.uses_int()) || (!integer && !args[2].typ.uses_string()) {
		return error('expected a matching parent column and root key')
	}
	root := if integer { args[2].int_value().str() } else { args[2].string_value() }
	return RowCall{ table: table, spec: spec, ref: storage.RowReference{ table: spec.name(), commit_cid: cid }, limit: limit, parent: parent, root: root }
}

fn (backend PollyBackend) describe_row_function(request vsql.TableFunctionRequest) !vsql.TableFunctionPlan {
	call := backend.row_call(request)!
	columns := match request.name {
		'POLLY_HISTORY' {
			[fts_column('COMMIT_CID', .is_varchar), fts_column('PARENT_CID', .is_varchar),
				fts_column('OPERATION', .is_varchar), fts_column('COMMITTED_AT', .is_bigint)]
		}
		'POLLY_DESCENDANTS' { [fts_column('NODE_ID', .is_varchar), fts_column('DEPTH', .is_bigint)] }
		else { call.table.columns }
	}
	return vsql.TableFunctionPlan{ columns: columns, detail: '${request.name} ${call.spec.name()}' }
}

fn (mut backend PollyBackend) open_row_function(request vsql.TableFunctionRequest) !vsql.ScanCursor {
	call := backend.row_call(request)!
	mut rows := []vsql.BackendRow{}
	match request.name {
		'POLLY_HISTORY' {
			for change in backend.db.row_history(call.ref, call.limit)! {
				rows << vsql.BackendRow{
					key:    change.commit_cid.bytes()
					values: {
						'COMMIT_CID':   vsql.new_varchar_value(change.commit_cid)
						'PARENT_CID':   vsql.new_varchar_value(change.parent_cid)
						'OPERATION':    vsql.new_varchar_value(change.operation)
						'COMMITTED_AT': vsql.new_bigint_value(change.committed_at)
					}
				}
			}
		}
		'POLLY_DESCENDANTS' { rows = backend.descendant_rows(call)! }
		else {
			row, found := backend.db.resolve_row_ref(call.ref)!
			if found { rows << backend.backend_row(call.table, call.spec, row)! }
		}
	}
	return &SearchResultCursor{ rows: rows }
}

fn node_key(value storage.ColumnValue) !string {
	match value {
		i64 { return value.str() }
		string { return value }
		else { return error('unsupported hierarchy key') }
	}
}

fn (mut backend PollyBackend) descendant_rows(call RowCall) ![]vsql.BackendRow {
	mut reader := backend.db.snapshot_table_reader_for_commit(call.ref.commit_cid, call.ref.table)!
	mut cursor := reader.scan_cursor(50001)!
	pk := call.spec.table.primary_key[0]
	cursor.project([pk, call.parent])!
	mut children := map[string][]string{}
	mut present := false
	for i := 0; ; i++ {
		row, found := cursor.next_row()!
		if !found { break }
		if i >= 50000 { return error('hierarchy exceeds 50000 rows') }
		id := node_key(row.data.get(pk)!)!
		if id == call.root { present = true }
		parent := row.data.get(call.parent)!
		if parent !is storage.NullValue { children[node_key(parent)!] << id }
	}
	mut rows := []vsql.BackendRow{}
	if !present { return rows }
	mut seen := {
		call.root: true
	}
	mut level := [call.root]
	for depth in 1 .. call.limit + 1 {
		mut next := []string{}
		for id in level {
			for child in children[id] {
				if child in seen { continue }
				seen[child] = true
				next << child
				rows << vsql.BackendRow{
					key:    child.bytes()
					values: {
						'NODE_ID': vsql.new_varchar_value(child)
						'DEPTH':   vsql.new_bigint_value(depth)
					}
				}
			}
		}
		if next.len == 0 { break }
		level = next.clone()
	}
	return rows
}
