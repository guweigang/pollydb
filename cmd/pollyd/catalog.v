module main

import pollypg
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
}

fn new_daemon_catalog(registry pollymeta.Registry) !&DaemonCatalog {
	return &DaemonCatalog{
		registry:    registry
		mutex:       sync.new_mutex()
		maintenance: storage.MemoryDatabase.new('main')!
	}
}

fn (mut catalog DaemonCatalog) database_names() ![]string {
	mut names := catalog.registry.connectable_databases()!.keys()
	mut mutex := catalog.mutex
	mutex.@lock()
	names << catalog.memory.keys()
	mutex.unlock()
	names << pollymeta.maintenance_database
	names.sort()
	return names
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
	engine := pollysql.parse_engine(engine_name) or {
		return error_with_code(err.msg(), vsql.sqlstate_to_int('22023'))
	}
	if !pollymeta.valid_database_name(name) {
		return error_with_code('invalid database name: ${name}', vsql.sqlstate_to_int('42602'))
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
		entry := catalog.registry.create_managed_database(name, engine.str(), initialize) or {
			return daemon_creation_error(err)
		}
		catalog.memory[name] = LiveDatabase{ entry: entry, store: store }
		return
	}
	catalog.registry.create_managed_database(name, engine.str(), initialize) or {
		return daemon_creation_error(err)
	}
}

fn daemon_creation_error(err IError) IError {
	if err.code() == pollymeta.duplicate_database_name {
		return error_with_code(err.msg(), vsql.sqlstate_to_int('42P04'))
	}
	return err
}

fn (mut catalog DaemonCatalog) open_session(name string) !pollypg.PgDatabaseSession {
	if name == pollymeta.maintenance_database {
		mut db := pollysql.open_memory(mut catalog.maintenance, 'main')!
		return catalog.session(mut db, none)
	}
	if local := catalog.local_database(name) {
		mut store := local.store
		mut db := pollysql.open_memory(mut store, 'main')!
		return catalog.session(mut db, local.entry)
	}
	databases := catalog.registry.connectable_databases()!
	entry := databases[name] or {
		return error_with_code('database "${name}" does not exist', vsql.sqlstate_to_int('3D000'))
	}
	engine := pollysql.parse_engine(entry.engine)!
	branch := if engine == .pollytree { detect_default_branch(entry.location) } else { '' }
	factory := sql_connections(DaemonOptions{ engine: engine, database: entry.location }, branch)!
	mut db := factory() or {
		return error_with_code('could not open database "${name}": ${err}', vsql.sqlstate_to_int('08006'))
	}
	return catalog.session(mut db, entry)
}

fn (mut catalog DaemonCatalog) session(mut db vsql.Connection, entry ?pollymeta.Database) pollypg.PgDatabaseSession {
	registry := catalog.registry
	db.set_create_database_handler(fn [mut catalog] (name string, engine string) ! {
		catalog.create_database(name, engine)!
	})
	return pollypg.PgDatabaseSession{
		connection:          &db
		list_database_names: fn [mut catalog] () ![]string {
			return catalog.database_names()
		}
		on_session_closed:   fn [registry, entry] (name string, committed_writes i64) {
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
