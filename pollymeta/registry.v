module pollymeta

import crypto.sha256
import os
import os.filelock
import rand
import storage
import sync
import time

const registry_mutex = sync.new_mutex()
const registry_branch = 'main'
const database_table = 'databases'
const change_table = 'database_changes'
const heads_table = 'database_heads'
const names_table = 'database_names'

pub struct Registry {
pub:
	root string
mut:
	owns_daemon bool
	security_cache ?&SecurityCache
	audit_worker ?AuditWorker
}

pub struct Database {
pub:
	id              string
	pg_oid          i64
	owner_user_id   string
	is_system       bool
	engine          string
	location        string
	default_branch  string
	state           string
	created_at      i64
	connection_name string
	blob_binding string
	name            string
}

pub struct Change {
pub:
	id          string
	database_id string
	branch      string
	operation   string
	commit_cid  string
	parent_cid  string
	author      string
	message     string
	write_count i64
	occurred_at i64
	recorded_at i64
}

pub fn open_default() !Registry {
	override := os.getenv('POLLYTREE_META_DIR')
	root := if override == '' {
		os.join_path(os.config_dir()!, 'PollyTree', 'meta')
	} else {
		override
	}
	return Registry{ root: os.real_path(os.abs_path(root)), security_cache: &SecurityCache{} }
}

pub fn (registry Registry) is_system_database(location string) bool {
	return os.real_path(os.abs_path(location)) == os.real_path(registry.root)
}

fn (registry Registry) acquire() !filelock.FileLock {
	mut mutex := registry_mutex
	mutex.@lock()
	return registry.lock_file() or {
		mutex.unlock()
		return err
	}
}

fn (registry Registry) lock_file() !filelock.FileLock {
	os.mkdir_all(registry.root)!
	path := os.join_path(registry.root, 'meta.lock')
	mut handle := os.open_append(path)!
	handle.close()
	mut guard := filelock.new_file(path, filelock.LockOptions{ mode: .exclusive })
	guard.acquire()!
	return guard
}

fn release(mut guard filelock.FileLock) {
	guard.release()
	mut mutex := registry_mutex
	mutex.unlock()
}

fn (registry Registry) open_store() !storage.PersistentDatabase {
	paths := storage.local_backend_paths(registry.root)
	mut db := if os.exists(paths.repository_meta) || os.exists(paths.catalog_meta) {
		storage.PersistentDatabase.open_with_journal(registry.root, registry_branch)!
	} else {
		storage.PersistentDatabase.init(registry.root, registry_branch)!
	}
	initialize_catalog(mut db) or {
		db.close_without_checkpoint()
		return err
	}
	return db
}

fn read_session(mut db storage.PersistentDatabase) !storage.DatabaseSession {
	head := db.branch(registry_branch)!
	// Scan individual table ranges without materializing unrelated Meta tables.
	return db.begin_session(storage.SessionOptions.for_commit(registry_branch, head.commit_cid))
}

fn meta_table(name string, key string, strings []string, numbers []string) !storage.TypedTableSpec {
	mut columns := []storage.ColumnDef{}
	for field in strings {
		columns << storage.ColumnDef.new(field, .string_, false)!
	}
	for field in numbers {
		columns << storage.ColumnDef.new(field, .i64_, false)!
	}
	return storage.TypedTableSpec.new(storage.TableDef.new(name, columns, [key])!, [])
}

fn initialize_catalog(mut db storage.PersistentDatabase) ! {
	if !db.has_table(database_table) {
		db.register_table(meta_table(database_table, 'id', [
			'id',
			'engine',
			'location',
			'default_branch',
			'state',
		], ['created_at'])!)!
	}
	if !db.has_table(change_table) {
		db.register_table(meta_table(change_table, 'id', [
			'id',
			'database_id',
			'branch',
			'operation',
			'commit_cid',
			'parent_cid',
			'author',
			'message',
		], ['write_count', 'occurred_at', 'recorded_at'])!)!
	}
	if !db.has_table('database_storage') {
		db.register_table(meta_table('database_storage','id',['id','backend'],[])!)!
	}
	if !db.has_table(names_table) {
		db.register_table(meta_table(names_table, 'id', ['id', 'name'], [])!)!
	}
	if !db.has_table(heads_table) {
		db.register_table(meta_table(heads_table, 'id', ['id', 'database_id', 'branch', 'commit_cid'],
			[])!)!
	}
	migrate_meta_catalog(mut db)!
}

fn legacy_database_from_row(row storage.TypedRowData) !Database {
	return Database{
		id:             row.get('id')! as string
		engine:         row.get('engine')! as string
		location:       row.get('location')! as string
		default_branch: row.get('default_branch')! as string
		state:          row.get('state')! as string
		created_at:     row.get('created_at')! as i64
	}
}

fn database_from_row(row storage.TypedRowData) !Database {
	entry := legacy_database_from_row(row)!
	return Database{
		...entry
		pg_oid: row.get('pg_oid')! as i64
		owner_user_id: row.get('owner_user_id')! as string
		is_system: row.get('is_system')! as bool
	}
}

fn (entry Database) row() storage.TypedRowData {
	mut row := storage.TypedRowData.new()
	row.set('id', entry.id)
	row.set('pg_oid', entry.pg_oid)
	row.set('owner_user_id', entry.owner_user_id)
	row.set('is_system', entry.is_system)
	row.set('engine', entry.engine)
	row.set('location', entry.location)
	row.set('default_branch', entry.default_branch)
	row.set('state', entry.state)
	row.set('created_at', entry.created_at)
	return row
}

fn change_from_row(row storage.TypedRowData) !Change {
	return Change{
		id:          row.get('id')! as string
		database_id: row.get('database_id')! as string
		branch:      row.get('branch')! as string
		operation:   row.get('operation')! as string
		commit_cid:  row.get('commit_cid')! as string
		parent_cid:  row.get('parent_cid')! as string
		author:      row.get('author')! as string
		message:     row.get('message')! as string
		write_count: row.get('write_count')! as i64
		occurred_at: row.get('occurred_at')! as i64
		recorded_at: row.get('recorded_at')! as i64
	}
}

fn (event Change) row() storage.TypedRowData {
	mut row := storage.TypedRowData.new()
	row.set('id', event.id)
	row.set('database_id', event.database_id)
	row.set('branch', event.branch)
	row.set('operation', event.operation)
	row.set('commit_cid', event.commit_cid)
	row.set('parent_cid', event.parent_cid)
	row.set('author', event.author)
	row.set('message', event.message)
	row.set('write_count', event.write_count)
	row.set('occurred_at', event.occurred_at)
	row.set('recorded_at', event.recorded_at)
	return row
}

fn append_event(mut writes storage.TypedWriteSet, event Change) {
	writes.put(change_table, event.id.bytes(), event.row())
}

fn apply(mut db storage.PersistentDatabase, writes storage.TypedWriteSet, message string) ! {
	if writes.len() > 0 {
		session := db.open_session(registry_branch)!
		mut tx := session.begin_working_set(mut db)!
		tx.apply_write_set(writes, storage.ChunkConfig.default())!
		tx.commit(mut db, meta_commit(message))!
	}
}

fn meta_commit(message string) storage.CommitMeta {
	return storage.CommitMeta{ author: 'polly meta', message: message, timestamp: time.utc().unix() }
}

fn registered_database(mut db storage.PersistentDatabase, id string) !(Database, bool) {
	if db.branch(registry_branch)!.commit_cid == '' {
		return Database{}, false
	}
	session := db.open_session(registry_branch)!
	item := session.get_row(mut db, database_table, id.bytes()) or {
		if err.msg().contains('not found') {
			return Database{}, false
		}
		return err
	}
	return database_from_row(item.data)!, true
}

// register returns an existing durable database's identity on repeated opens.
// Each process-local memory database gets its own identity.
pub fn (registry Registry) register(engine string, location string, branch string, created bool) !Database {
	canonical := if engine == 'memory' { '' } else { os.real_path(location) }
	mut id := if engine == 'memory' {
		rand.uuid_v4()
	} else {
		sha256.hexhash('${engine}\x00${canonical}')
	}
	mut guard := registry.acquire()!
	defer {
		release(mut guard)
	}
	mut db := registry.open_store()!
	defer {
		db.close_without_checkpoint()
	}
	existing, found := registered_database(mut db, id)!
	if found && existing.engine == engine && existing.location == canonical {
		return existing
	}
	if engine != 'memory' {
		// A restored database keeps its identity when moved to a new path.
		for database in read_registry_databases(mut db)! {
			if database.engine == engine && database.location == canonical {
				return database
			}
		}
		if found {
			id = sha256.hexhash(rand.uuid_v4())
		}
	}
	now := time.utc().unix_nano()
	entry := Database{
		id:             id
		pg_oid:         next_database_oid(mut db)!
		owner_user_id:  system_user_id
		engine:         engine
		location:       canonical
		default_branch: branch
		state:          'open'
		created_at:     now
	}
	mut writes := storage.TypedWriteSet.new()
	writes.put(database_table, id.bytes(), entry.row())
	append_event(mut writes, Change{
		id:          rand.uuid_v4()
		database_id: id
		branch:      branch
		operation:   if created { 'create' } else { 'discover' }
		occurred_at: now
		recorded_at: now
	})
	apply(mut db, writes, 'register ${engine} database')!
	return entry
}

pub fn (registry Registry) finish_sql(entry Database, branch string, writes_committed i64) ! {
	registry.record_sql(entry, branch, writes_committed, true)!
}

// record_daemon_sql records a session's writes without closing its database.
pub fn (registry Registry) record_daemon_sql(entry Database, branch string, writes_committed i64) ! {
	registry.record_sql(entry, branch, writes_committed, false)!
}

fn (registry Registry) record_sql(entry Database, branch string, writes_committed i64, close_memory bool) ! {
	if entry.engine == 'pollytree' && !entry.is_s3() {
		return registry.sync_pollytree(entry)
	}
	if writes_committed == 0 && (!close_memory || entry.engine != 'memory') {
		return
	}
	mut guard := registry.acquire()!
	defer {
		release(mut guard)
	}
	mut db := registry.open_store()!
	defer {
		db.close_without_checkpoint()
	}
	now := time.utc().unix_nano()
	mut writes := storage.TypedWriteSet.new()
	if writes_committed > 0 {
		append_event(mut writes, Change{
			id:          rand.uuid_v4()
			database_id: entry.id
			branch:      branch
			operation:   'sql_commit'
			write_count: writes_committed
			occurred_at: now
			recorded_at: now
		})
	}
	if close_memory && entry.engine == 'memory' {
		closed := Database{ ...entry, state: 'closed' }
		writes.put(database_table, entry.id.bytes(), closed.row())
		append_event(mut writes, Change{
			id:          rand.uuid_v4()
			database_id: entry.id
			branch:      branch
			operation:   'close'
			occurred_at: now
			recorded_at: now
		})
	}
	apply(mut db, writes, 'record ${entry.engine} SQL changes')!
}

fn (registry Registry) sync_pollytree(entry Database) ! {
	mut source := storage.open_database(entry.location, entry.default_branch)!
	defer {
		source.close_without_checkpoint()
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
	mut writes := storage.TypedWriteSet.new()
	for branch in source.branch_names() {
		id := sha256.hexhash('${entry.id}\x00${branch}')
		head := source.branch(branch)!.commit_cid
		row := session.get_row(mut db, heads_table, id.bytes()) or { storage.TypedSchemaRow{} }
		previous := if row.primary_key.len == 0 {
			''
		} else {
			row.data.get('commit_cid')! as string
		}
		if row.primary_key.len > 0 && previous == head {
			continue
		}
		now := time.utc().unix_nano()
		mut pending := []storage.Commit{}
		for commit in source.branch_log(branch, 0)! {
			if commit.cid == previous {
				break
			}
			pending << commit
		}
		for i, commit in pending.reverse() {
			key := '${id}:${commit.cid}'
			// A branch may be reset and later revisit an already imported commit.
			if _ := session.get_row(mut db, change_table, key.bytes()) {
				continue
			}
			append_event(mut writes, Change{
				id:          key
				database_id: entry.id
				branch:      branch
				operation:   'commit'
				commit_cid:  commit.cid
				parent_cid:  commit.parent_cids[0] or { '' }
				author:      commit.meta.author
				message:     commit.meta.message
				write_count: 1
				occurred_at: commit.meta.timestamp * 1000000000
				recorded_at: now + i
			})
		}
		mut new_head := storage.TypedRowData.new()
		new_head.set('id', id)
		new_head.set('database_id', entry.id)
		new_head.set('branch', branch)
		new_head.set('commit_cid', head)
		writes.put(heads_table, id.bytes(), new_head)
	}
	apply(mut db, writes, 'import database commit history')!
}

pub fn (registry Registry) databases() ![]Database {
	mut guard := registry.acquire()!
	defer {
		release(mut guard)
	}
	mut db := registry.open_store()!
	defer {
		db.close_without_checkpoint()
	}
	return registry.with_connection_names(read_registry_databases(mut db)!)
}

fn read_registry_databases(mut db storage.PersistentDatabase) ![]Database {
	session := read_session(mut db)!
	return read_database_rows(session, mut db)
}

fn read_database_rows(session storage.DatabaseSession, mut db storage.PersistentDatabase) ![]Database {
	if session.commit_cid == '' {
		return []
	}
	rows := session.scan_table(mut db, database_table, 0)!
	mut backends := map[string]string{}
	if db.has_table('database_storage') {
	for item in session.scan_table(mut db, 'database_storage', 0)! {
		backends[item.data.get('id')! as string] = item.data.get('backend')! as string
	}
	}
	mut names := map[string]string{}
	for item in session.scan_table(mut db, names_table, 0)! {
		names[item.data.get('id')! as string] = item.data.get('name')! as string
	}
	mut entries := []Database{}
	for item in rows {
		entry := database_from_row(item.data)!
		if !entry.is_system {
			entries << Database{ ...entry, name: names[entry.id], blob_binding: backends[entry.id] }
		}
	}
	entries.sort(a.created_at < b.created_at)
	return entries
}

pub fn (registry Registry) history(id string) ![]Change {
	entries := registry.databases()!
	entry := entries.filter(it.id == id)[0] or { return error('database is not registered: ${id}') }
	if entry.engine == 'pollytree' && os.is_dir(entry.location) {
		registry.sync_pollytree(entry)!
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
	rows := session.scan_table(mut db, change_table, 0)!
	mut events := []Change{}
	for item in rows {
		if item.data.get('database_id')! as string == id {
			events << change_from_row(item.data)!
		}
	}
	events.sort(a.recorded_at < b.recorded_at)
	return events
}
