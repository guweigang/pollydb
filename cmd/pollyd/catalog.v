module main

import pollypg
import pollyhub
import pollymeta
import pollysql
import storage
import sync
import vsql

struct LiveDatabase {
	entry pollymeta.Database
	store &storage.MemoryDatabase
}

@[heap]
struct DaemonCatalog {
	registry pollymeta.Registry
	mutex    &sync.Mutex
mut:
	maintenance &storage.MemoryDatabase
	memory      map[string]LiveDatabase
	s3_config   S3Options
	s3_mounts   map[string]S3Mount
}

fn new_daemon_catalog(registry pollymeta.Registry) !&DaemonCatalog {
	return &DaemonCatalog{
		registry:    registry
		mutex:       sync.new_mutex()
		maintenance: storage.MemoryDatabase.new('main')!
	}
}

fn (mut catalog DaemonCatalog) database_names() ![]string {
	mut names := []string{}
	for name, entry in catalog.registry.connectable_databases()! {
		if catalog.database_available(name, entry) {
			names << name
		}
	}
	mut mutex := catalog.mutex
	mutex.@lock()
	names << catalog.memory.keys()
	mutex.unlock()
	names << pollymeta.maintenance_database
	names.sort()
	return names
}

fn (catalog DaemonCatalog) database_available(name string, entry pollymeta.Database) bool {
	if entry.is_s3() || (entry.engine == 'pollytree' && catalog.s3_config.selects(name)) {
		return name in catalog.s3_mounts
	}
	return true
}

fn (mut catalog DaemonCatalog) local_database(name string) ?LiveDatabase {
	mut mutex := catalog.mutex
	mutex.@lock()
	defer {
		mutex.unlock()
	}
	return catalog.memory[name] or { none }
}

fn (mut catalog DaemonCatalog) create_database(name string, engine_name string) ! {
	catalog.create_database_as(name, engine_name, none)!
}

fn (mut catalog DaemonCatalog) create_database_as(name string, engine_name string, owner ?pollyhub.User) ! {
	engine := pollysql.parse_engine(engine_name) or {
		return error_with_code(err.msg(), vsql.sqlstate_to_int('22023'))
	}
	if !pollymeta.valid_database_name(name) {
		return error_with_code('invalid database name: ${name}', vsql.sqlstate_to_int('42602'))
	}
	if engine == .pollytree && catalog.s3_config.selects(name) {
		return error_with_code('creating S3 databases over SQL is not available yet', vsql.sqlstate_to_int('0A000'))
	}
	initialize := fn [engine] (location string) ! {
		mut connection := pollysql.create_database(location, pollysql.CreateOptions{ engine: engine })!
		connection.close()
	}
	if engine == .memory {
		store := storage.MemoryDatabase.new('main')!
		mut mutex := catalog.mutex
		mutex.@lock()
		defer {
			mutex.unlock()
		}
		entry := catalog.publish_managed_database(name, engine.str(), owner, initialize) or {
			return daemon_creation_error(err)
		}
		catalog.memory[name] = LiveDatabase{ entry: entry, store: store }
		return
	}
	catalog.publish_managed_database(name, engine.str(), owner, initialize) or {
		return daemon_creation_error(err)
	}
}

fn (catalog DaemonCatalog) publish_managed_database(name string, engine string, owner ?pollyhub.User, initialize pollymeta.ManagedDatabaseCreator) !pollymeta.Database {
	if user := owner {
		return catalog.registry.create_managed_database_owned(name, engine, user.id, initialize)
	}
	return catalog.registry.create_managed_database(name, engine, initialize)
}

fn daemon_creation_error(err IError) IError {
	if err.code() == pollymeta.duplicate_database_name {
		return error_with_code(err.msg(), vsql.sqlstate_to_int('42P04'))
	}
	return err
}

fn (mut catalog DaemonCatalog) open_session(name string) !pollypg.PgDatabaseSession {
	return catalog.open_session_as(name, none)
}

fn (mut catalog DaemonCatalog) open_session_as(name string, actor ?pollyhub.User) !pollypg.PgDatabaseSession {
	if name == pollymeta.maintenance_database {
		if user := actor {
			audit_hub(catalog.registry, user.name, '', '', 'login', 'pg', true)
		}
		mut db := pollysql.open_memory(mut catalog.maintenance, 'main')!
		return catalog.session_as(mut db, none, actor)
	}
	if local := catalog.local_database(name) {
		catalog.require_connect(actor, local.entry)!
		mut store := local.store
		mut db := pollysql.open_memory(mut store, 'main')!
		return catalog.session_as(mut db, local.entry, actor)
	}
	if mount := catalog.s3_mounts[name] {
		catalog.require_connect(actor, mount.entry)!
		mut db := mount.open(if user := actor { user.name } else { '' })!
		return catalog.session_as(mut db, mount.entry, actor)
	}
	databases := catalog.registry.connectable_databases()!
	entry := databases[name] or {
		return error_with_code('database "${name}" does not exist', vsql.sqlstate_to_int('3D000'))
	}
	if entry.is_s3() || (entry.engine == 'pollytree' && catalog.s3_config.selects(name)) {
		return error_with_code('S3 database ${name} is not mounted', vsql.sqlstate_to_int('3D000'))
	}
	catalog.require_connect(actor, entry)!
	engine := pollysql.parse_engine(entry.engine)!
	branch := if engine == .pollytree { detect_default_branch(entry.location) } else { '' }
	mut db := if actor != none && engine == .pollytree {
		pollysql.open_managed(entry.location, branch, branch, actor.name)!
	} else {
		factory := sql_connections(DaemonOptions{ engine: engine, database: entry.location }, branch)!
		factory()!
	}
	return catalog.session_as(mut db, entry, actor)
}

fn (catalog DaemonCatalog) require_connect(actor ?pollyhub.User, entry pollymeta.Database) ! {
	if user := actor {
		state := catalog.registry.read_security()!
		state.authorize(user, entry.id, .reader) or {
			audit_hub(catalog.registry, user.name, entry.id, '', 'connect', 'pg', false)
			return hub_permission_error(err)
		}
		audit_hub(catalog.registry, user.name, entry.id, '', 'connect', 'pg', true)
	}
}

fn (mut catalog DaemonCatalog) session_as(mut db vsql.Connection, entry ?pollymeta.Database, actor ?pollyhub.User) pollypg.PgDatabaseSession {
	registry := catalog.registry
	if user := actor {
		configure_hub_session(mut db, HubSession{ registry: registry, user: user, database: entry })
	}
	db.set_create_database_handler(fn [mut catalog, actor] (name string, engine string) ! {
		catalog.create_database_as(name, engine, actor)!
	})
	return pollypg.PgDatabaseSession{
		connection:             &db
		list_database_names:    fn [mut catalog, actor] () ![]string {
			return catalog.visible_database_names(actor)
		}
		list_catalog_roles:     fn [registry] () ![]pollypg.PgCatalogRole {
			return cluster_roles(registry)
		}
		list_catalog_databases: fn [mut catalog, actor, registry] () ![]pollypg.PgCatalogDatabase {
			return cluster_databases(registry, catalog.visible_database_names(actor)!)
		}
		list_dump_settings: fn [registry, entry, actor] () !pollypg.PgDumpDatabaseSettings {
			database := entry or { return pollypg.PgDumpDatabaseSettings{} }
			user := actor or { return pollypg.PgDumpDatabaseSettings{} }
			settings := registry.dump_database_settings(database.id, user.id, user.name)!
			return pollypg.PgDumpDatabaseSettings{
				oid: settings.oid
				owner: settings.owner
				grants: settings.grants.map(pollypg.PgDumpDatabaseGrant{ name: it.name, role: it.role })
			}
		}
		on_session_closed:      fn [registry, entry] (name string, committed_writes i64) {
			if target := entry {
				if committed_writes > 0 {
					registry.record_daemon_sql(target, target.default_branch, committed_writes) or {
						eprintln('pollyd: Meta history update failed for ${name}: ${err}')
					}
				}
			}
		}
	}
}

fn (mut catalog DaemonCatalog) visible_database_names(actor ?pollyhub.User) ![]string {
	if user := actor {
		state := catalog.registry.read_security()!
		current := state.active_user(user.name)!
		if !current.sysadmin {
			mut names := [pollymeta.maintenance_database]
			for entry in catalog.registry.databases()! {
				if entry.connection_name != '' && catalog.database_available(entry.connection_name, entry)
					&& hub_can_connect(state, current, entry.id) {
					names << entry.connection_name
				}
			}
			names.sort()
			return names
		}
	}
	return catalog.database_names()
}

fn hub_can_connect(state pollyhub.SecurityState, user pollyhub.User, database_id string) bool {
	state.authorize(user, database_id, .reader) or { return false }
	return true
}

fn cluster_roles(registry pollymeta.Registry) ![]pollypg.PgCatalogRole {
	return registry.catalog_roles()!.map(pollypg.PgCatalogRole{
		oid:       it.oid
		name:      it.name
		can_login: it.can_login
		login_enabled: it.login_enabled
		sysadmin:  it.sysadmin
	})
}

fn cluster_databases(registry pollymeta.Registry, visible []string) ![]pollypg.PgCatalogDatabase {
	mut rows := []pollypg.PgCatalogDatabase{}
	for entry in registry.catalog_databases()! {
		if entry.name in visible {
			rows << pollypg.PgCatalogDatabase{ oid: entry.oid, owner_oid: entry.owner_oid, name: entry.name, allowconn: entry.registered.state == 'open', connect_roles: entry.connect_roles, public_connect: entry.registered.is_system }
		}
	}
	rows.sort(a.name < b.name)
	return rows
}

fn bound_cluster_database(registry pollymeta.Registry, entry pollymeta.Database, name string) ![]pollypg.PgCatalogDatabase {
	for row in registry.catalog_databases()! {
		if row.registered.id == entry.id {
			return [pollypg.PgCatalogDatabase{ oid: row.oid, owner_oid: row.owner_oid, name: name, allowconn: row.registered.state == 'open', connect_roles: row.connect_roles }]
		}
	}
	return []
}
