module pollysql

import storage
import vsql

// Scan comparisons already bind typed integer parameters for this execution.
// Use exactly the same physical encoding as INSERT, in declared key order.
fn primary_scan_key(spec storage.TypedTableSpec, request vsql.ScanRequest) ?[]u8 {
	keys := spec.table.primary_key
	if keys.len == 0 || request.equalities.len < keys.len { return none }
	labels := sql_column_names(spec)
	names := spec.table.columns.map(it.name)
	mut row := storage.TypedRowData.new()
	for name in keys {
		pos := names.index(name)
		if pos < 0 || pos >= labels.len { return none }
		col := spec.table.columns[pos]
		is_int := col.typ == .i64_
		is_plain_str := col.typ == .string_ && !col.fixed_characters
			&& col.sql_fixed_kind == .none && col.sql_temporal_kind == .none
		if !is_int && !is_plain_str { return none }
		for eq in request.equalities {
			if eq.column == labels[pos] {
				if is_int && eq.value.typ.uses_int() {
					row.set(name, eq.value.int_value())
					break
				}
				if is_plain_str && eq.value.typ.typ in [.is_varchar, .is_character] {
					row.set(name, eq.value.string_value())
					break
				}
			}
		}
		if !row.has(name) { return none }
	}
	return primary_key(spec.table, row) or { none }
}

// Learn the mapping while an ordinary scan is already visiting all rows.
// A LIMIT, closed cursor, failed read or mismatched key cannot publish it.
struct CheckingPrimaryScan {
	proof PrimaryLookup
mut:
	backend  &PollyBackend
	rows     PollyRowScan
	mismatch bool
}

fn (mut scan CheckingPrimaryScan) next_row() !(storage.TypedSchemaRow, bool) {
	row, found := scan.rows.next_row() or {
		scan.mismatch = true
		return err
	}
	if !scan.mismatch {
		if !found {
			scan.backend.remember_primary_proof(scan.proof.root, scan.proof.table)
		} else if scan.proof.table.primary_key.len == 1 {
			value := row.data.get(scan.proof.table.primary_key[0]) or {
				scan.mismatch = true
				return row, true
			}
			scan.mismatch = match value {
				i64 { value.str() != row.primary_key.bytestr() }
				string { value != row.primary_key.bytestr() }
				else { true }
			}
		} else {
			key := primary_key(scan.proof.table, row.data) or {
				scan.mismatch = true
				return row, true
			}
			scan.mismatch = key != row.primary_key
		}
	}
	return row, found
}

fn primary_result(row storage.TypedSchemaRow, found bool) PollyRowScan {
	return &MaterializedRowScan{ rows: if found { [row] } else { []storage.TypedSchemaRow{} } }
}

fn primary_check_projection(native []string, keys []string) []string {
	if native.len == 0 {
		return native
	}
	mut merged := native.clone()
	for key in keys {
		if key !in merged {
			merged << key
		}
	}
	return merged
}

fn (mut backend PollyBackend) primary_read(spec storage.TypedTableSpec, key []u8, native []string) !PollyRowScan {
	if backend.read_only {
		mut reader := backend.db.snapshot_table_reader_for_commit(backend.read_head, spec.name())!
		if backend.has_primary_proof(reader.root_cid, spec.table) {
			backend.primary_proof = PrimaryLookup{reader.root_cid, spec.table}
			row, found := reader.find_row(key, native)!
			return primary_result(row, found)
		}
		mut cursor := reader.scan_cursor(0)!
		check_native := primary_check_projection(native, spec.table.primary_key)
		if check_native.len > 0 { cursor.project(check_native)! }
		return &CheckingPrimaryScan{ backend: backend, rows: cursor, proof: PrimaryLookup{reader.root_cid, spec.table} }
	}
	tx := backend.tx.transaction()
	root := tx.current_tree().root.cid
	if backend.has_primary_proof(root, spec.table) {
		backend.primary_proof = PrimaryLookup{root, spec.table}
		view := tx.indexed_view(spec.name())!
		row, found := view.schema.find_row(key, native)!
		return primary_result(row, found)
	}
	mut cursor := backend.tx.table_cursor(spec.name(), [], 0)!
	check_native := primary_check_projection(native, spec.table.primary_key)
	if check_native.len > 0 { cursor.project(check_native)! }
	return &CheckingPrimaryScan{ backend: backend, rows: cursor, proof: PrimaryLookup{root, spec.table} }
}
