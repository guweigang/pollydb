module pollysql

import storage

// Native writes and ADD PRIMARY KEY can leave arbitrary physical addresses.
// Keep a single proof per connection, without retaining rows or tree nodes.
// The mixed root and full table definition must both match, including after
// a savepoint restore, DDL, or a branch change.
struct PrimaryLookup {
	root  string
	table storage.TableDef
}

fn (proof PrimaryLookup) matches(root string, table storage.TableDef) bool {
	return root != '' && proof.root == root && proof.table == table
}

fn (mut backend PollyBackend) primary_lookup(spec storage.TypedTableSpec) !(storage.TableView, bool) {
	tx := backend.tx.transaction()
	root := tx.current_tree().root.cid
	if root == '' || backend.primary_proof.matches(root, spec.table) {
		return tx.indexed_view(spec.name())!.schema.table, true
	}
	mut cursor := backend.tx.table_cursor(spec.name(), [], 0)!
	view := cursor.view.schema.table
	cursor.project(spec.table.primary_key)!
	for {
		row, found := cursor.next_row()!
		if !found { break }
		if primary_key(spec.table, row.data)! != row.primary_key { return view, false }
	}
	backend.primary_proof = PrimaryLookup{root, spec.table}
	return view, true
}

// A non-key UPDATE or DELETE preserves the mapping unless storage can
// rewrite a key implicitly, including through a chain of foreign keys.
fn (backend PollyBackend) can_preserve_primary(spec storage.TypedTableSpec) bool {
	if !backend.primary_proof.matches(backend.tx.transaction().current_tree().root.cid, spec.table) {
		return false
	}
	for col in spec.table.columns {
		if col.auto_update_current_timestamp && col.name in spec.table.primary_key {
			return false
		}
	}
	for fk in backend.tx.sql_constraints(spec.name()) {
		if fk.referenced_table != '' && fk.columns.any(it in spec.table.primary_key)
			&& (fk.on_update in [.cascade, .set_null, .set_default]
			|| fk.on_delete in [.set_null, .set_default]) {
			return false
		}
	}
	return true
}
