module pollymeta

import pollyhub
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
	mut roles := registry.security_snapshot()!.roles.values()
	roles.sort(a.name < b.name)
	return roles
}

pub fn (registry Registry) catalog_role_name(oid i64) !(string, bool) {
	snapshot := registry.security_snapshot()!
	role := snapshot.roles[oid] or { return '', false }
	return role.name, true
}

// catalog_databases supplies the system row and all registered databases for
// deployments that already restrict the catalog to the connected mount.
pub fn (registry Registry) catalog_databases() ![]CatalogDatabase {
	return registry.catalog_databases_for(none)
}

// Both visibility and the directory fields come from the same Meta commit.
// Connection names still reflect the local stores that are currently present.
pub fn (registry Registry) catalog_databases_for(actor ?pollyhub.User) ![]CatalogDatabase {
	snapshot := registry.security_snapshot()!
	mut current := ?pollyhub.User(none)
	if identity := actor {
		user := snapshot.state.active_user(identity.name)!
		if user.id != identity.id {
			return error('invalid session identity')
		}
		current = user
	}
	entries := registry.with_connection_names(snapshot.databases[1..].map(it.registered))!
	mut rows := [snapshot.databases[0]]
	for i, entry in entries {
		if user := current {
			snapshot.state.authorize(user, entry.id, .reader) or { continue }
		}
		rows << CatalogDatabase{
			...snapshot.databases[i + 1]
			name: entry.connection_name
			registered: entry
		}
	}
	return rows
}

fn read_catalog_databases(session storage.DatabaseSession, mut db storage.PersistentDatabase, state pollyhub.SecurityState, users map[string]CatalogRole) ![]CatalogDatabase {
	mut connect_roles := map[string][]string{}
	for _, membership in state.memberships {
		user := users[membership.user_id] or { return error('database grantee is absent from Meta') }
		connect_roles[membership.database_id] << user.name
	}
	for _, mut names in connect_roles {
		names.sort()
	}
	maintenance := session.get_row(mut db, database_table, system_database_id.bytes())!
	system := database_from_row(maintenance.data)!
	mut rows := [catalog_database(system, maintenance_database, users, connect_roles[system.id])!]
	for entry in read_database_rows(session, mut db)! {
		rows << catalog_database(entry, entry.connection_name, users, connect_roles[entry.id])!
	}
	return rows
}

fn catalog_database(entry Database, name string, users map[string]CatalogRole, connect_roles []string) !CatalogDatabase {
	owner := users[entry.owner_user_id] or { return error('database owner is absent from Meta') }
	return CatalogDatabase{ oid: entry.pg_oid, name: name, owner_oid: owner.oid, registered: entry, connect_roles: connect_roles }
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
	session := read_session(mut db)!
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
	session := read_session(mut db)!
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
