module pollymeta

import os
import rand
import storage
import time

// Restrict managed lifecycle operations to a durable identity. Explicit
// external stores are managed only after an administrator binds their identity.
pub fn (registry Registry) is_managed_database(entry Database) bool {
	return !entry.is_system && entry.engine == 'pollytree' && !entry.is_s3()
		&& (entry.blob_binding != '' || os.dir(os.dir(entry.location)) == os.join_path(registry.root, 'managed'))
}

pub fn (registry Registry) change_managed(expected Database, action string, destination string, actor string) ! {
	if !registry.is_managed_database(expected) { return error('explicit mount') }
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	entries := read_registry_databases(mut db)!
	current := entries.filter(it.id == expected.id)[0] or { return error('unknown database') }
	if current.name != expected.name || current.state != expected.state || current.location != expected.location {
		return error('database changed')
	}
	next := match action {
		'detach' {
			if current.state != 'open' { return error('expected open database') }
			'detached'
		}
		'attach' {
			if current.state != 'detached' { return error('expected detached database') }
			'open'
		}
		'archive' {
			if current.state != 'open' { return error('expected open database') }
			'archived'
		}
		'delete' {
			if current.state != 'archived' { return error('archive before recycling') }
			'deleted'
		}
		'restore' {
			if current.state !in ['archived', 'deleted'] {
				return error('expected inactive database')
			}
			'open'
		}
		'rename' {
			if current.state != 'open' { return error('expected open database') }
			'open'
		}
		else { return error('unsupported operation') }
	}
	name := if action == 'rename' { destination } else { current.name }
	if !valid_database_name(name) || internal_database_alias(name) || name == maintenance_database
		|| entries.any(it.id != current.id && (it.name == name || preferred_database_name(it) == name)) {
		return error('database name unavailable')
	}
	mut writes := storage.TypedWriteSet.new()
	updated := Database{ ...current, state: next }
	writes.put(database_table, current.id.bytes(), updated.row())
	if action == 'rename' {
		mut binding := storage.TypedRowData.new()
		binding.set('id', current.id)
		binding.set('name', name)
		writes.put(names_table, current.id.bytes(), binding)
	}
	now := time.utc().unix_nano()
	append_event(mut writes, Change{
		id:          rand.uuid_v4()
		database_id: current.id
		branch:      current.default_branch
		operation:   action
		author:      actor
		message:     current.name + ' -> ' + name
		occurred_at: now
		recorded_at: now
	})
	apply(mut db, writes, action + ' managed database ' + current.name)!
}

// Bind an existing repository to a name without replacing its identity,
// owner, grants, or object namespace. Never infer a binding from its path.
pub fn (registry Registry) attach_repository(name string, path string, backend string, actor string) !Database {
	root := os.real_path(path)
	if !valid_database_name(name) || internal_database_alias(name) || name in [
		'postgres',
		'template0',
		'template1',
	]
		|| registry.is_system_database(root) || !os.is_file(os.join_path(root, '.pollydb', 'repo.meta')) {
		return error('invalid database name or repository')
	}
	if backend != 'local' {
		loc := storage.parse_s3_location(backend)!
		if loc.prefix == '' || backend != 's3://' + loc.bucket + '/' + loc.prefix.trim('/') {
			return error('expected a dedicated canonical S3 prefix')
		}
	}
	storage.repository_metrics(root)!
	entry := registry.register('pollytree', root, 'main', false)!
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	entries := read_registry_databases(mut db)!
	current := entries.filter(it.id == entry.id)[0] or { return error('unknown repository') }
	if current.location != root || current.state != 'open' || current.name != '' || current.blob_binding != '' {
		if current.location == root && current.state == 'open' && current.name == name && current.blob_binding == backend {
			return current
		}
		return error('repository already bound or inactive')
	}
	for other in entries {
		if other.id == current.id { continue }
		if other.name == name || preferred_database_name(other) == name {
			return error('database name unavailable')
		}
		if backend != 'local' && other.blob_binding.starts_with('s3://') && (backend == other.blob_binding
			|| backend.starts_with(other.blob_binding + '/') || other.blob_binding.starts_with(backend + '/')) {
			return error('object namespace already assigned')
		}
	}
	mut writes := storage.TypedWriteSet.new()
	mut binding := storage.TypedRowData.new()
	binding.set('id', current.id)
	binding.set('name', name)
	writes.put(names_table, current.id.bytes(), binding)
	mut backend_row := storage.TypedRowData.new()
	backend_row.set('id', current.id)
	backend_row.set('backend', backend)
	writes.put('database_storage', current.id.bytes(), backend_row)
	now := time.utc().unix_nano()
	append_event(mut writes, Change{
		id:          rand.uuid_v4()
		database_id: current.id
		branch:      current.default_branch
		operation:   'attach'
		author:      actor
		message:     name
		occurred_at: now
		recorded_at: now
	})
	apply(mut db, writes, 'attach database ' + name)!
	return Database{ ...current, name: name, connection_name: name, blob_binding: backend }
}
