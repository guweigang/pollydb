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
