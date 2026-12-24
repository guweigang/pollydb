module pollysql

import core
import storage
import sync

// Native writes and ADD PRIMARY KEY can leave arbitrary physical addresses.
// Keep a single proof per connection, without retaining rows or tree nodes.
// The mixed root and full table definition must both match, including after
// a savepoint restore, DDL, or a branch change.
struct PrimaryLookup {
	root  string
	table storage.TableDef
}

@[heap]
struct SharedPrimaryProofCache {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	entries core.FifoCache[storage.TableDef] = core.FifoCache[storage.TableDef]{
		capacity: 64
	}
}

const shared_primary_proof_cache = &SharedPrimaryProofCache{}

fn shared_primary_proof_key(root_dir string, root_cid string, table_name string) string {
	return root_dir + '\x00' + root_cid + '\x00' + table_name
}

fn (proof PrimaryLookup) matches(root string, table storage.TableDef) bool {
	return root != '' && proof.root == root && proof.table == table
}

fn (backend PollyBackend) has_primary_proof(root string, table storage.TableDef) bool {
	if backend.primary_proof.matches(root, table) {
		return true
	}
	if root == '' || backend.root_dir == '' {
		return false
	}
	key := shared_primary_proof_key(backend.root_dir, root, table.name)
	mut cache := shared_primary_proof_cache
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	proved := cache.entries.get(key) or { return false }
	return proved == table
}

fn (mut backend PollyBackend) remember_primary_proof(root string, table storage.TableDef) {
	if root == '' {
		return
	}
	backend.primary_proof = PrimaryLookup{root, table}
	if backend.root_dir == '' {
		return
	}
	key := shared_primary_proof_key(backend.root_dir, root, table.name)
	mut cache := shared_primary_proof_cache
	mut mutex := cache.mutex
	mutex.@lock()
	cache.entries.put(key, table)
	mutex.unlock()
}

fn (mut backend PollyBackend) primary_lookup(spec storage.TypedTableSpec) !(storage.TableView, bool) {
	tx := backend.tx.transaction()
	root := tx.current_tree().root.cid
	if root == '' || backend.has_primary_proof(root, spec.table) {
		if root != '' {
			backend.primary_proof = PrimaryLookup{root, spec.table}
		}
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
	backend.remember_primary_proof(root, spec.table)
	return view, true
}

// A non-key UPDATE or DELETE preserves the mapping unless storage can
// rewrite a key implicitly, including through a chain of foreign keys.
fn (backend PollyBackend) can_preserve_primary(spec storage.TypedTableSpec) bool {
	if !backend.has_primary_proof(backend.tx.transaction().current_tree().root.cid, spec.table) {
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
