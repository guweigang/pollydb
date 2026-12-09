module pollymeta

import storage

pub struct CatalogRole {
pub:
	oid           i64
	name          string
	can_login     bool
	login_enabled bool
	sysadmin      bool
}

pub struct CatalogDatabase {
pub:
	oid           i64
	name          string
	owner_oid     i64
	registered    Database
	connect_roles []string
}

// catalog_roles reports password availability without exposing verifiers.
pub fn (registry Registry) catalog_roles() ![]CatalogRole {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	session := db.open_session(registry_branch)!
	mut has_password := map[string]bool{}
	for row in session.scan_table(mut db, passwords_table, 0)! {
		has_password[row.data.get('user_id')! as string] = true
	}
	mut roles := []CatalogRole{}
	for row in session.scan_table(mut db, users_table, 0)! {
		user := decode_user(row.data, map[string]string{})!
		roles << CatalogRole{
			oid:           user.pg_oid
			name:          user.name
			can_login:     user.login && has_password[user.id]
			login_enabled: user.login
			sysadmin:      user.sysadmin
		}
	}
	roles.sort(a.name < b.name)
	return roles
}

// catalog_databases supplies the internal maintenance row as well as registered databases.
pub fn (registry Registry) catalog_databases() ![]CatalogDatabase {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	session := db.open_session(registry_branch)!
	mut role_oids := map[string]i64{}
	mut role_names := map[string]string{}
	for row in session.scan_table(mut db, users_table, 0)! {
		id := row.data.get('user_id')! as string
		role_oids[id] = row.data.get('pg_oid')! as i64
		role_names[id] = row.data.get('user_name')! as string
	}
	// PG only needs the names of explicit grantees. Keep the ACL projection
	// in the same Meta snapshot as the database and owner records.
	mut connect_roles := map[string][]string{}
	for row in session.scan_table(mut db, memberships_table, 0)! {
		database_id := row.data.get('database_id')! as string
		user_id := row.data.get('user_id')! as string
		connect_roles[database_id] << role_names[user_id]
	}
	for _, mut names in connect_roles {
		names.sort()
	}
	entries := registry.with_connection_names(read_registry_databases(mut db)!)!
	maintenance := session.get_row(mut db, database_table, system_database_id.bytes())!
	system := database_from_row(maintenance.data)!
	mut result := [catalog_database(system, maintenance_database, role_oids, connect_roles[system.id])!]
	for entry in entries {
		result << catalog_database(entry, entry.connection_name, role_oids, connect_roles[entry.id])!
	}
	return result
}

fn catalog_database(entry Database, name string, role_oids map[string]i64, connect_roles []string) !CatalogDatabase {
	owner_oid := role_oids[entry.owner_user_id] or { return error('database owner is absent from Meta') }
	return CatalogDatabase{ oid: entry.pg_oid, name: name, owner_oid: owner_oid, registered: entry, connect_roles: connect_roles }
}

pub struct DumpDatabaseRole {
pub:
	name string
	role string
}

pub struct DumpDatabaseSettings {
pub:
	oid    i64
	owner  string
	grants []DumpDatabaseRole
}

// dump_database_settings derives a database's restore properties from a single
// Meta read. PostgreSQL CONNECT ACLs cannot represent PollyHub's access levels.
pub fn (registry Registry) dump_database_settings(database_id string, actor_id string, actor_name string) !DumpDatabaseSettings {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	session := db.open_session(registry_branch)!
	state := read_security_state(session, mut db)!
	actor := state.active_user(actor_name)!
	if actor.id != actor_id || !actor.sysadmin {
		return DumpDatabaseSettings{}
	}
	entry, found := registered_database(mut db, database_id)!
	if !found || entry.is_system {
		return DumpDatabaseSettings{}
	}
	mut names := map[string]string{}
	names[system_user_id] = system_user_name
	for _, user in state.users {
		names[user.id] = user.name
	}
	owner := names[entry.owner_user_id] or { return error('database owner is absent from Meta') }
	mut grants := []DumpDatabaseRole{}
	for _, membership in state.memberships {
		if membership.database_id == database_id {
			name := names[membership.user_id] or { return error('database grantee is absent from Meta') }
			grants << DumpDatabaseRole{ name: name, role: membership.role.str() }
		}
	}
	grants.sort(a.name < b.name)
	return DumpDatabaseSettings{ oid: entry.pg_oid, owner: owner, grants: grants }
}

pub fn (registry Registry) restore_database_owner(database_id string, owner string, actor_id string, actor_name string) ! {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	session := db.open_session(registry_branch)!
	state := read_security_state(session, mut db)!
	actor := state.active_user(actor_name)!
	if actor.id != actor_id || !actor.sysadmin {
		return error('system administrator privileges are required')
	}
	entry, found := registered_database(mut db, database_id)!
	if !found || entry.is_system {
		return error('database is unavailable for ownership restore')
	}
	owner_id := if owner == system_user_name {
		system_user_id
	} else {
		user := state.users[owner] or { return error('unknown database owner: ${owner}') }
		user.id
	}
	if entry.owner_user_id != owner_id {
		mut writes := storage.TypedWriteSet.new()
		updated := Database{ ...entry, owner_user_id: owner_id }
		writes.put(database_table, entry.id.bytes(), updated.row())
		apply(mut db, writes, 'restore database owner')!
	}
}
