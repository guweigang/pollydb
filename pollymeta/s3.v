module pollymeta

import crypto.sha256
import storage
import time

// Remote entries use the repository URI for identity, independent of the
// node's cache location. Existing local registrations reserve their names.
pub fn (registry Registry) register_s3(name string, uri string, branch string) !Database {
	if !valid_database_name(name) || name == maintenance_database || internal_database_alias(name) {
		return error('invalid S3 database name: ${name}')
	}
	storage.parse_s3_location(uri)!
	id := sha256.hexhash('pollytree\x00${uri}')
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	entries := registry.with_connection_names(read_registry_databases(mut db)!)!
	for entry in entries {
		if entry.id == id && entry.location == uri && entry.name == name {
			return entry
		}
		if entry.id == id || entry.name == name || entry.connection_name == name {
			return error_with_code('database ${name} conflicts with an existing registration', duplicate_database_name)
		}
	}
	entry := Database{
		id:              id
		pg_oid:          next_database_oid(mut db)!
		owner_user_id:   system_user_id
		engine:          'pollytree'
		location:        uri
		default_branch:  branch
		state:           'open'
		created_at:      time.utc().unix_nano()
		connection_name: name
		name:            name
	}
	mut write := storage.TypedWriteSet.new()
	write.put(database_table, id.bytes(), entry.row())
	mut binding := storage.TypedRowData.new()
	binding.set('id', id)
	binding.set('name', name)
	write.put(names_table, id.bytes(), binding)
	apply(mut db, write, 'register S3 database')!
	return entry
}

pub fn (entry Database) is_s3() bool {
	return entry.engine == 'pollytree' && entry.location.starts_with('s3://')
}
