module pollysql

import storage
import encoding.hex
import vsql

fn (mut backend PollyBackend) make_ref(args []vsql.Value) !vsql.Value {
	if args.any(it.is_null) { return vsql.new_null_value(.is_varchar) }
	table, spec := backend.historical_table(vsql.TableFunctionRequest{
		schema: backend.connection.current_schema_name()
		args:   [args[0]]
	}, 1)!
	cols := spec.table.primary_key_columns()!
	if cols.len != 1 { return error('REF requires one integer or character primary key') }
	pk := cols[0]
	if !((pk.typ == .i64_ && args[1].typ.uses_int()) || (pk.typ == .string_ && args[1].typ.uses_string())) {
		return error('REF key type does not match primary key')
	}
	cid := args[2].string_value()
	if cid.len != 64 || hex.decode(cid)!.len != 32 { return error('expected full commit ID') }
	id := if args[1].typ.uses_int() { args[1].int_value().str() } else { args[1].string_value() }
	mut key := id.bytes()
	row, found := backend.db.resolve_row_ref(storage.RowReference{spec.name(), key, cid})!
	// Native writes and later-added primary keys need not use SQL addresses.
	if !found || node_key(row.data.get(pk.name)!)! != id {
		mut reader := backend.db.snapshot_table_reader_for_commit(cid, spec.name())!
		mut cursor := reader.scan_cursor(0)!
		cursor.project([pk.name])!
		for {
			candidate, ok := cursor.next_row()!
			if !ok { return error('REF target not found at specified commit') }
			if node_key(candidate.data.get(pk.name)!)! == id {
				key = candidate.primary_key.clone()
				break
			}
		}
	}
	return vsql.new_varchar_value('pr1:${table.name.str().bytes().hex()}:${key.hex()}:${cid}')
}

fn expand_ref(request vsql.TableFunctionRequest) !vsql.TableFunctionRequest {
	token := request.args[0]
	if token.is_null || !token.typ.uses_string() { return error('expected REF') }
	parts := token.string_value().split(':')
	if parts.len != 4 || parts[0] != 'pr1' || parts[3].len != 64 || hex.decode(parts[3])!.len != 32 {
		return error('malformed REF')
	}
	table := hex.decode(parts[1])!.bytestr()
	mut args := [vsql.new_varchar_value(table), vsql.new_varchar_value(parts[2]),
		vsql.new_varchar_value(parts[3])]
	if request.name == 'POLLY_HISTORY' { args << request.args[1] }
	return vsql.TableFunctionRequest{ ...request, name: if request.name == 'DEREF' {
		'POLLY_ROW_AT'
	} else {
		request.name
	}, args: args }
}
