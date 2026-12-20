module pollymeta

import crypto.sha256
import os
import os.filelock
import rand
import storage
import time

pub const duplicate_database_name = 80101
pub const maintenance_database = 'postgres'

pub type ManagedDatabaseCreator = fn (string) !

pub type ManagedBucketCreator = fn (string) !string

fn (registry Registry) daemon_lock_path() string {
	return os.join_path(registry.root, 'pollyd.lock')
}

// lock_daemon grants one process ownership of managed memory databases in Meta.
pub fn (mut registry Registry) lock_daemon() !filelock.FileLock {
	if registry.owns_daemon {
		return error('this registry already owns the pollyd lock')
	}
	mut meta_guard := registry.acquire()!
	defer {
		release(mut meta_guard)
	}
	path := registry.daemon_lock_path()
	mut file := os.open_append(path)!
	file.close()
	mut guard := filelock.new_file(path, filelock.LockOptions{ mode: .exclusive })
	if !guard.try_acquire() {
		return error('another pollyd is using this Meta registry')
	}
	registry.owns_daemon = true
	registry.security_cache = &SecurityCache{}
	return guard
}

// unlock_daemon releases the process lease acquired with lock_daemon.
pub fn (mut registry Registry) unlock_daemon(mut guard filelock.FileLock) {
	guard.release()
	registry.owns_daemon = false
	registry.security_cache = none
}

fn (registry Registry) daemon_is_running() bool {
	// POSIX record locks are per process. A second descriptor opened here
	// would let the owner acquire and accidentally release its own lease.
	if registry.owns_daemon {
		return true
	}
	path := registry.daemon_lock_path()
	if !os.is_file(path) {
		return false
	}
	mut guard := filelock.new_file(path, filelock.LockOptions{ mode: .exclusive })
	if guard.try_acquire() {
		guard.release()
		return false
	}
	return true
}

pub fn valid_database_name(name string) bool {
	if name == '' || name.len > 63 {
		return false
	}
	for c in name.bytes() {
		if !((c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
			|| c == `_` || c == `-`) {
			return false
		}
	}
	return true
}

fn internal_database_alias(name string) bool {
	if !name.starts_with('db_') || name.len != 35 {
		return false
	}
	return name[3..].bytes().all((it >= `0` && it <= `9`) || (it >= `a` && it <= `f`))
}

// create_managed_database reserves the name and publishes its Meta entry together with its creation event.
pub fn (registry Registry) create_managed_database(name string, engine string, initialize ManagedDatabaseCreator) !Database {
	return registry.create_managed_database_owned(name, engine, system_user_id, initialize)
}

pub fn (registry Registry) create_managed_database_owned(name string, engine string, owner_user_id string, initialize ManagedDatabaseCreator, namespace ...string) !Database {
	return registry.create_managed_entry(name, engine, owner_user_id, false, fn [initialize] (path string) !string {
		initialize(path)!
		return ''
	}, namespace[0] or { '' })
}

pub fn (registry Registry) create_managed_bucket(name string, owner_user_id string, initialize ManagedBucketCreator) !Database {
	return registry.create_managed_entry(name, 'pollytree', owner_user_id, true, initialize)
}

fn (registry Registry) create_managed_entry(name string, engine string, owner_user_id string, bucket bool, initialize ManagedBucketCreator, namespace ...string) !Database {
	if !valid_database_name(name) || internal_database_alias(name) {
		return error('invalid database name: ${name}')
	}
	if name == maintenance_database {
		return error_with_code('database "${name}" already exists', duplicate_database_name)
	}
	if engine !in ['pollytree', 'file', 'memory'] {
		return error('unknown database engine: ${engine}')
	}
	mut guard := registry.acquire()!
	defer {
		release(mut guard)
	}
	mut db := registry.open_store()!
	defer {
		db.close_without_checkpoint()
	}
	session := db.open_session(registry_branch)!
	session.get_row(mut db, users_table, owner_user_id.bytes())!
	for entry in read_registry_databases(mut db)! {
		if entry.state == 'archived' && !registry.is_managed_database(entry) {
			continue
		}
		if (entry.name == name && (entry.engine != 'memory' || entry.state == 'open'))
			|| (registry.is_durable(entry) && (preferred_database_name(entry) == name
				|| stable_database_name(entry) == name)) {
			return error_with_code('database "${name}" already exists', duplicate_database_name)
		}
	}
	mut directory := ''
	mut location := ''
	mut publication_attempted := false
	mut remote := false
	defer {
		if (!publication_attempted || remote) && directory != '' {
			os.rmdir_all(directory) or {}
		}
	}
	if engine != 'memory' {
		managed := os.join_path(registry.root, if bucket { 'managed-buckets' } else { 'managed' })
		os.mkdir_all(managed)!
		candidate := os.join_path(managed, rand.uuid_v4())
		os.mkdir(candidate)!
		directory = candidate
		location = os.join_path(directory, if engine == 'file' { name + '.pollydb' } else { name })
		backend := initialize(location)!
		remote = backend != ''
		location = if remote { backend } else { os.real_path(location) }
	}
	id := if engine == 'memory' {
		rand.uuid_v4()
	} else {
		sha256.hexhash('${engine}\x00${location}')
	}
	base := namespace[0] or { '' }
	binding_uri := if base in ['','local'] { base } else { base + id }
	if binding_uri.starts_with('s3://') {
		for other in read_registry_databases(mut db)! {
			if other.blob_binding.starts_with('s3://') && (binding_uri == other.blob_binding ||
				binding_uri.starts_with(other.blob_binding+'/') || other.blob_binding.starts_with(binding_uri+'/')) {
				return error('object namespace already assigned')
			}
		}
	}
	now := time.utc().unix_nano()
	entry := Database{
		id:              id
		pg_oid:          next_database_oid(mut db)!
		owner_user_id:   owner_user_id
		name:            name
		engine:          engine
		location:        location
		default_branch:  if engine == 'file' { '' } else { 'main' }
		state:           'open'
		created_at:      now
		connection_name: name
		blob_binding: binding_uri
	}
	mut writes := storage.TypedWriteSet.new()
	writes.put(database_table, entry.id.bytes(), entry.row())
	mut binding := storage.TypedRowData.new()
	binding.set('id', entry.id)
	binding.set('name', name)
	writes.put(names_table, entry.id.bytes(), binding)
	if binding_uri != '' {
		mut backend_row := storage.TypedRowData.new()
		backend_row.set('id',entry.id)
		backend_row.set('backend',binding_uri)
		writes.put('database_storage',entry.id.bytes(),backend_row)
	}
	append_event(mut writes, Change{
		id:          rand.uuid_v4()
		database_id: entry.id
		branch:      entry.default_branch
		operation:   if bucket { 'create_bucket' } else { 'create' }
		occurred_at: now
		recorded_at: now
	})
	// A publication error may follow a durable journal write. Keep initialized
	// storage once publication starts so a recovered Meta entry remains valid.
	publication_attempted = true
	apply(mut db, writes, 'create database ${name}')!
	return entry
}

// close_daemon_memory records the end of memory databases owned by the prior daemon.
pub fn (registry Registry) close_daemon_memory() ! {
	mut guard := registry.acquire()!
	defer {
		release(mut guard)
	}
	mut db := registry.open_store()!
	defer {
		db.close_without_checkpoint()
	}
	mut writes := storage.TypedWriteSet.new()
	now := time.utc().unix_nano()
	for entry in read_registry_databases(mut db)! {
		if entry.engine == 'memory' && entry.name != '' && entry.state == 'open' {
			closed := Database{ ...entry, state: 'closed' }
			writes.put(database_table, entry.id.bytes(), closed.row())
			append_event(mut writes, Change{
				id:          rand.uuid_v4()
				database_id: entry.id
				branch:      entry.default_branch
				operation:   'close'
				occurred_at: now
				recorded_at: now
			})
		}
	}
	apply(mut db, writes, 'close daemon memory databases')!
}
