module pollymeta

import encoding.hex
import os
import os.filelock
import pollyhub
import storage
import sync
import time

pub type SecurityUpdate = fn (mut pollyhub.SecurityState) !

// Readers retain immutable snapshots while the cache moves to a newer head.
struct SecuritySnapshot {
	head string
	state pollyhub.SecurityState
	roles map[i64]CatalogRole
	databases []CatalogDatabase
}

@[heap]
struct SecurityCache {
	mutex &sync.Mutex = sync.new_mutex()
	// Coordinate head validation with the start and end of audit writes.
	// The background worker releases this gate before opening the writer.
	publication &sync.RwMutex = sync.new_rwmutex()
mut:
	snapshot SecuritySnapshot
	audit_snapshot ?SecuritySnapshot
	// Accessed only under the registry writer lock, never by auth readers.
	audit_writer storage.WriteCursor
}

fn (cache &SecurityCache) get() (SecuritySnapshot, bool) {
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if snapshot := cache.audit_snapshot {
		return snapshot, true
	}
	return cache.snapshot, false
}

fn (mut cache SecurityCache) store(snapshot SecuritySnapshot) {
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	cache.snapshot = snapshot
}

fn (mut cache SecurityCache) advance_audit(base string, head string) {
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if cache.snapshot.head != '' && cache.snapshot.head == base {
		cache.snapshot = SecuritySnapshot{ ...cache.snapshot, head: head }
	}
}

fn (mut cache SecurityCache) pin_audit_snapshot(snapshot SecuritySnapshot) {
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	cache.audit_snapshot = snapshot
}

fn (mut cache SecurityCache) unpin_audit_snapshot() {
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	cache.audit_snapshot = none
}

fn copy_security_state(state pollyhub.SecurityState) pollyhub.SecurityState {
	return pollyhub.SecurityState{
		users: state.users.clone()
		memberships: state.memberships.clone()
		tokens: state.tokens.clone()
		policies: state.policies.clone()
		migrations: state.migrations.clone()
	}
}

// lock_security_setup serializes bootstrap with the lifetime of a trusted fixture.
pub fn (registry Registry) lock_security_setup() !filelock.FileLock {
	os.mkdir_all(registry.root)!
	path := os.join_path(registry.root, 'security-setup.lock')
	mut file := os.open_append(path)!
	file.close()
	mut guard := filelock.new_file(path, filelock.LockOptions{ mode: .exclusive })
	if !guard.try_acquire() {
		return error('PollyHub setup is locked by another process')
	}
	return guard
}

fn read_security_state(session storage.DatabaseSession, mut db storage.PersistentDatabase) !pollyhub.SecurityState {
	state, _ := read_security_and_roles(session, mut db)!
	return state
}

fn read_security_and_roles(session storage.DatabaseSession, mut db storage.PersistentDatabase) !(pollyhub.SecurityState, map[string]CatalogRole) {
	mut passwords := map[string]string{}
	for row in session.scan_table(mut db, passwords_table, 0)! {
		passwords[row.data.get('user_id')! as string] = row.data.get('scram_verifier')! as string
	}
	mut state := pollyhub.SecurityState{}
	mut roles := map[string]CatalogRole{}
	for row in session.scan_table(mut db, users_table, 0)! {
		user := decode_user(row.data, passwords)!
		roles[user.id] = CatalogRole{
			oid: user.pg_oid
			name: user.name
			can_login: user.login && user.id in passwords
			login_enabled: user.login
			sysadmin: user.sysadmin
		}
		if user.id != system_user_id {
			state.users[user.name] = user
		}
	}
	for row in session.scan_table(mut db, memberships_table, 0)! {
		record := row.data
		role := match record.get('role')! as string {
			'reader' { pollyhub.RepoRole.reader }
			'writer' { pollyhub.RepoRole.writer }
			'admin' { pollyhub.RepoRole.admin }
			else { return error('invalid Meta membership role') }
		}
		state.grant(record.get('database_id')! as string, record.get('user_id')! as string, role)
	}
	for row in session.scan_table(mut db, tokens_table, 0)! {
		record := row.data
		user_id := record.get('user_id')! as string
		name := record.get('token_name')! as string
		expires := record.get('expires_at')! as string
		state.tokens['${user_id}:${name}'] = pollyhub.AccessToken{
			user_id: user_id
			name:    name
			digest:  (record.get('token_digest')! as []u8).hex()
			expires: time.parse_rfc3339(expires.replace(' ', 'T'))!.unix()
			revoked: record.get('revoked')! as bool
		}
	}
	for row in session.scan_table(mut db, policies_table, 0)! {
		record := row.data
		mode := match record.get('write_mode')! as string {
			'open' { pollyhub.WriteMode.open }
			'merge_only' { pollyhub.WriteMode.merge_only }
			'read_only' { pollyhub.WriteMode.read_only }
			else { return error('invalid Meta branch write mode') }
		}
		state.set_write_mode(record.get('database_id')! as string, record.get('branch_name')! as string, mode)
	}
	for row in session.scan_table(mut db, migrations_table, 0)! {
		state.migrations[row.data.get('database_id')! as string] = true
	}
	return state, roles
}

fn decode_user(row storage.TypedRowData, verifiers map[string]string) !pollyhub.User {
	id := row.get('user_id')! as string
	return pollyhub.User{
		id:       id
		pg_oid:   row.get('pg_oid')! as i64
		name:     row.get('user_name')! as string
		verifier: verifiers[id]
		login:    row.get('login_enabled')! as bool
		sysadmin: row.get('is_sysadmin')! as bool
	}
}

pub fn (registry Registry) read_security() !pollyhub.SecurityState {
	return copy_security_state(registry.security_snapshot()!.state)
}

// Resolve the live name and grants at one published Meta head. A managed
// database may have been archived or replaced since the connection opened.
pub fn (registry Registry) connection_security(database ?Database) !pollyhub.SecurityState {
	snapshot := registry.security_snapshot()!
	if entry := database {
		if registry.is_managed_bucket(entry) || registry.is_managed_database(entry) {
			// Explicit names do not depend on the preferred names of other
			// stores. Recheck the live ID, state and files on every statement.
			for row in snapshot.databases {
				current := row.registered
				if current.id != entry.id || current.name == '' {
					continue
				}
				if current.name != entry.connection_name || current.state != 'open'
					|| !registry.is_durable(current) || !database_present(current) {
					return error('bucket is archived')
				}
				return copy_security_state(snapshot.state)
			}
			entries := registry.with_connection_names(snapshot.databases[1..].map(it.registered))!
			for current in entries {
				if current.connection_name != '' && current.connection_name == entry.connection_name
					&& current.id == entry.id && registry.is_durable(current) {
					return copy_security_state(snapshot.state)
				}
			}
			return error('bucket is archived')
		}
	}
	return copy_security_state(snapshot.state)
}

fn (registry Registry) security_snapshot() !SecuritySnapshot {
	snapshot, found := registry.read_guarded_security()!
	if found {
		return snapshot
	}
	// Initialization and legacy migration are writers. Never acquire the
	// registry writer lock while holding the cache publication gate.
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	return registry.read_security_snapshot(mut db)
}

fn (registry Registry) read_guarded_security() !(SecuritySnapshot, bool) {
	if cache := registry.security_cache {
		mut gate := cache.publication
		gate.rlock()
		defer { gate.runlock() }
		return registry.read_published_security()
	}
	return registry.read_published_security()
}

fn (registry Registry) read_published_security() !(SecuritySnapshot, bool) {
	if cache := registry.security_cache {
		snapshot, pinned := cache.get()
		if pinned {
			return snapshot, true
		}
	}
	paths := storage.local_backend_paths(registry.root)
	if os.exists(paths.repository_meta) && os.exists(paths.catalog_meta) {
		if cache := registry.security_cache {
			snapshot, _ := cache.get()
			if snapshot.head != '' {
				repository := storage.Repository.open_published(paths.repository_meta)!
				if repository.branch(registry_branch)!.commit_cid == snapshot.head {
					return snapshot, true
				}
			}
		}
		mut db := storage.PersistentDatabase.open_published(registry.root, registry_branch)!
		defer { db.close_without_checkpoint() }
		if db.has_table(database_table) && db.table_spec(database_table)!.table.has_column('pg_oid') {
			return registry.read_security_snapshot(mut db)!, true
		}
	}
	return SecuritySnapshot{}, false
}

fn (registry Registry) pin_audit_security() ! {
	if mut cache := registry.security_cache {
		mut gate := cache.publication
		gate.@lock()
		defer { gate.unlock() }
		snapshot, found := registry.read_published_security()!
		if found {
			cache.pin_audit_snapshot(snapshot)
		}
	}
}

fn (registry Registry) unpin_audit_security() {
	if mut cache := registry.security_cache {
		mut gate := cache.publication
		gate.@lock()
		defer { gate.unlock() }
		cache.unpin_audit_snapshot()
	}
}

fn (registry Registry) read_security_snapshot(mut db storage.PersistentDatabase) !SecuritySnapshot {
	session := read_session(mut db)!
	state, users := read_security_and_roles(session, mut db)!
	mut roles := map[i64]CatalogRole{}
	for _, role in users {
		roles[role.oid] = role
	}
	snapshot := SecuritySnapshot{
		head: session.commit_cid
		state: state
		roles: roles
		databases: read_catalog_databases(session, mut db, state, users)!
	}
	if mut cache := registry.security_cache {
		cache.store(snapshot)
	}
	return snapshot
}

fn user_row(user pollyhub.User) storage.TypedRowData {
	mut row := storage.TypedRowData.new()
	row.set('user_id', user.id)
	row.set('pg_oid', user.pg_oid)
	row.set('user_name', user.name)
	row.set('login_enabled', user.login)
	row.set('is_sysadmin', user.sysadmin)
	return row
}

fn security_state_rows(state pollyhub.SecurityState, imported_at map[string]string) !map[string]map[string]storage.TypedRowData {
	mut tables := map[string]map[string]storage.TypedRowData{}
	for name in [users_table, passwords_table, memberships_table, tokens_table, policies_table,
		migrations_table] {
		tables[name] = map[string]storage.TypedRowData{}
	}
	for _, user in state.users {
		tables[users_table][user.id] = user_row(user)
		if user.verifier != '' {
			mut row := storage.TypedRowData.new()
			row.set('user_id', user.id)
			row.set('scram_verifier', user.verifier)
			tables[passwords_table][user.id] = row
		}
	}
	for key, membership in state.memberships {
		mut row := storage.TypedRowData.new()
		row.set('database_id', membership.database_id)
		row.set('user_id', membership.user_id)
		row.set('role', membership.role.str())
		tables[memberships_table][key] = row
	}
	for key, token in state.tokens {
		mut row := storage.TypedRowData.new()
		row.set('user_id', token.user_id)
		row.set('token_name', token.name)
		row.set('token_digest', hex.decode(token.digest)!)
		row.set('expires_at', meta_utc(time.unix(token.expires)))
		row.set('revoked', token.revoked)
		tables[tokens_table][key] = row
	}
	for key, mode in state.policies {
		parts := key.split_nth(':', 2)
		if parts.len != 2 {
			return error('invalid branch policy identity')
		}
		mut row := storage.TypedRowData.new()
		row.set('database_id', parts[0])
		row.set('branch_name', parts[1])
		row.set('write_mode', mode.str())
		tables[policies_table][key] = row
	}
	for database_id, imported in state.migrations {
		if imported {
			mut row := storage.TypedRowData.new()
			row.set('database_id', database_id)
			row.set('imported_at', nullable_text(imported_at[database_id]))
			tables[migrations_table][database_id] = row
		}
	}
	return tables
}

fn nullable_text(value string) storage.ColumnValue {
	return if value == '' {
		storage.ColumnValue(storage.NullValue{})
	} else {
		storage.ColumnValue(value)
	}
}

fn optional_text(row storage.TypedRowData, column string) !string {
	value := row.get(column)!
	return if value is string { value } else { '' }
}

fn meta_utc(t time.Time) string {
	return '${t.format_ss()}.${t.nanosecond / 1000:06d}+00:00'
}

pub fn (registry Registry) update_security(update SecurityUpdate) ! {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	session := read_session(mut db)!
	mut state := read_security_state(session, mut db)!
	mut imported_at := map[string]string{}
	for row in session.scan_table(mut db, migrations_table, 0)! {
		imported_at[row.data.get('database_id')! as string] = optional_text(row.data, 'imported_at')!
	}
	previous := security_state_rows(state, imported_at)!
	identities := state.users.clone()
	update(mut state)!
	if state.users.len > 0 && !state.users.values().any(it.login && it.sysadmin && it.verifier != '') {
		return error('at least one system administrator must retain password login')
	}
	mut next_oid := next_meta_oid(mut db, users_table)!
	mut names := state.users.keys()
	names.sort()
	for name in names {
		mut user := state.users[name]
		if old := identities[name] {
			if user.id != old.id {
				return error('Meta user ID cannot change')
			}
			user.pg_oid = old.pg_oid
		} else {
			if next_oid > max_catalog_oid {
				return error('PostgreSQL role OID space is exhausted')
			}
			user.pg_oid = next_oid
			next_oid++
		}
		state.users[name] = user
	}
	for database_id, imported in state.migrations {
		if imported && database_id !in imported_at {
			imported_at[database_id] = meta_utc(time.utc())
		}
	}
	next := security_state_rows(state, imported_at)!
	mut writes := storage.TypedWriteSet.new()
	for table, rows in previous {
		for key, _ in rows {
			if key !in next[table] {
				writes.delete(table, key.bytes())
			}
		}
	}
	for table, rows in next {
		for key, row in rows {
			old := previous[table][key] or { storage.TypedRowData.new() }
			if !same_meta_row(row, old) {
				writes.put(table, key.bytes(), row)
			}
		}
	}
	apply(mut db, writes, 'update PollyHub authorization')!
}

fn same_meta_row(left storage.TypedRowData, right storage.TypedRowData) bool {
	return left.fields() == right.fields()
}

fn audit_row(id string, event pollyhub.SecurityAudit, user_id string, database_id string) storage.TypedRowData {
	mut row := storage.TypedRowData.new()
	row.set('event_id', id)
	row.set('occurred_at_ns', event.timestamp)
	row.set('user_id', nullable_text(user_id))
	row.set('actor_name', event.user)
	row.set('database_id', nullable_text(database_id))
	row.set('branch_name', nullable_text(event.branch))
	row.set('operation', event.operation)
	row.set('protocol', event.protocol)
	row.set('allowed', event.allowed)
	return row
}

fn (registry Registry) commit_audit_locked(entries []QueuedAudit) ! {
	// The registry's writer lock excludes permission changes while the audit
	// publishes. Pin permissions before opening the Meta writer, including
	// when the cache is cold or a permission change advanced the head.
	registry.pin_audit_security()!
	defer { registry.unpin_audit_security() }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	// Bound journal replay on every authorization check. Checkpoint under
	// the registry writer lock while readers can use the pinned snapshot.
	if storage.branch_head_journal_size(registry.root) >= 64 * 1024 {
		db.checkpoint()!
	}
	session := read_session(mut db)!
	mut user_ids := map[string]string{}
	for user in session.scan_table(mut db, users_table, 0)! {
		user_ids[user.data.get('user_name')! as string] = user.data.get('user_id')! as string
	}
	mut writes := storage.TypedWriteSet.new()
	mut reader := db.snapshot_table_reader_for_commit(session.commit_cid, audit_table)!
	for entry in entries {
		// A crash after committing Meta can leave an already applied event in the spool.
		_ := reader.get_row(entry.id.bytes()) or {
			if !err.msg().starts_with('key not found: ') {
				return err
			}
			event := entry.event
			writes.put(audit_table, entry.id.bytes(), audit_row(entry.id, event, user_ids[event.user], event.database_id))
			continue
		}
	}
	if writes.len() == 0 {
		return
	}
	base := db.branch(registry_branch)!
	write_session := db.open_session(registry_branch)!
	cfg := storage.ChunkConfig.default().with_write_diff(false).with_small_patch_limit(audit_publish_limit)
	meta := meta_commit('record PollyHub audit events')
	if mut cache := registry.security_cache {
		head := cache.audit_writer.apply(write_session, mut db, writes, cfg, meta)!
		cache.advance_audit(base.commit_cid, head.commit_cid)
	} else {
		_ = write_session.apply_write_set(mut db, writes, cfg, meta)!
	}
}

pub fn (registry Registry) security_audit(database_id string, limit int) ![]pollyhub.SecurityAudit {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	registry.flush_audit_locked()!
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	session := read_session(mut db)!
	mut events := []pollyhub.SecurityAudit{}
	for row in session.scan_table(mut db, audit_table, 0)! {
		data := row.data
		if optional_text(data, 'database_id')! == database_id {
			events << pollyhub.SecurityAudit{
				timestamp:   data.get('occurred_at_ns')! as i64
				user:        data.get('actor_name')! as string
				database_id: database_id
				branch:      optional_text(data, 'branch_name')!
				operation:   data.get('operation')! as string
				protocol:    data.get('protocol')! as string
				allowed:     data.get('allowed')! as bool
			}
		}
	}
	events.sort(a.timestamp > b.timestamp)
	return events[..if limit < events.len { limit } else { events.len }].clone()
}
