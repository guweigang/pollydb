module main

import net
import os
import sync
import pollypg
import pollymeta
import pollysql
import vsql

struct NamedDatabase {
	name     string
	engine   pollysql.Engine
	location string
}

struct MountedDatabases {
	router       pollypg.PgDatabaseRouter
	repositories map[string]RepositoryEndpoint
	entries      map[string]pollymeta.Database
}

fn parse_named_database(argument string) !NamedDatabase {
	parts := argument.split_nth('=', 2)
	if parts.len != 2 || parts[0] == '' || parts[0].len > 63 {
		return error('expected --db NAME=ENGINE[:PATH]')
	}
	name := parts[0]
	for b in name.bytes() {
		if !((b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || (b >= `0` && b <= `9`)
			|| b == `_` || b == `-`) {
			return error('invalid database name: ${name}')
		}
	}
	target := parts[1].split_nth(':', 2)
	engine := pollysql.parse_engine(target[0])!
	if engine == .memory {
		if target.len != 1 {
			return error('memory database ${name} does not take a path')
		}
		return NamedDatabase{ name: name, engine: engine }
	}
	if target.len != 2 || target[1] == '' {
		return error('database ${name} requires a path')
	}
	return NamedDatabase{
		name:     name
		engine:   engine
		location: os.abs_path(target[1])
	}
}

fn mount_named_databases(configs []NamedDatabase, registry ?pollymeta.Registry) !MountedDatabases {
	mut factories := map[string]pollypg.PgConnectionFactory{}
	mut repositories := map[string]RepositoryEndpoint{}
	mut entries := map[string]pollymeta.Database{}
	for cfg in configs {
		branch := if cfg.engine == .pollytree {
			detect_default_branch(cfg.location)
		} else {
			'main'
		}
		factory := sql_connections(DaemonOptions{
			engine:   cfg.engine
			database: cfg.location
		}, branch)!
		mut connection := factory() or { return error('cannot mount database ${cfg.name}: ${err}') }
		connection.close()
		factories[cfg.name] = factory
		if cfg.engine == .pollytree {
			repositories[cfg.name] = RepositoryEndpoint{ root_dir: os.real_path(cfg.location), default_branch: branch }
		}
		if meta := registry {
			if cfg.engine != .memory && !meta.is_system_database(cfg.location) {
				entries[cfg.name] = meta.register(cfg.engine.str(), cfg.location,
					if cfg.engine == .pollytree { branch } else { '' }, false) or {
					eprintln('pollyd: Meta registration failed for ${cfg.name}: ${err}')
					continue
				}
			}
			if cfg.engine == .memory {
				entries[cfg.name] = meta.register('memory', '', 'main', false)!
			}
		}
	}
	return MountedDatabases{
		router:       pollypg.PgDatabaseRouter{
			names:             factories.keys().sorted()
			open_database:     fn [factories] (name string) !&vsql.Connection {
				factory := factories[name] or {
					return error_with_code('database "${name}" does not exist', vsql.sqlstate_to_int('3D000'))
				}
				return factory()
			}
			on_session_closed: fn [registry, entries] (name string, committed_writes i64) {
				if committed_writes <= 0 {
					return
				}
				if meta := registry {
					entry := entries[name] or { return }
					meta.finish_sql(entry, entry.default_branch, committed_writes) or {
						eprintln('pollyd: Meta history update failed for ${name}: ${err}')
					}
				}
			}
		}
		entries:      entries
		repositories: repositories
	}
}

fn run_named_databases(options DaemonOptions, secured bool) ! {
	registry := pollymeta.open_default() or {
		eprintln('pollyd: Meta registry unavailable: ${err}')
		pollymeta.Registry{}
	}
	mounts := mount_named_databases(options.databases, if registry.root == '' {
		?pollymeta.Registry(none)
	} else {
		?pollymeta.Registry(registry)
	})!
	mut listener := pollypg.listen_pg(options.pg_port) or {
		return error('PostgreSQL listen failed on 127.0.0.1:${options.pg_port}: ${err}')
	}
	defer {
		listener.close() or {}
	}
	if mounts.repositories.len > 0 {
		start_http(RepositoryHttpHandler{ repositories: mounts.repositories, entries: mounts.entries, security: if secured {
			?pollymeta.Registry(registry)
		} else {
			none
		} }, options.http_addr)!
	}
	if secured {
		serve_hub_pg(mut listener, registry, fn [registry, mounts] (user_name string, database string) !pollypg.PgDatabaseSession {
			user := registry.read_security()!.active_user(user_name) or { return hub_permission_error(err) }
			entry := mounts.entries[database] or { return error_with_code('unknown database', vsql.sqlstate_to_int('3D000')) }
			session := HubSession{ registry: registry, user: user, database: entry }
			session.authorize_pg(vsql.SqlAccess{ operation: 'connect' })!
			mut db := if entry.engine == 'pollytree' {
				branch := detect_default_branch(entry.location)
				pollysql.open_managed(entry.location, branch, branch, user.name)!
			} else {
				mounts.router.open_database(database)!
			}
			configure_hub_session(mut db, session)
			return pollypg.PgDatabaseSession{
				connection: db
				names: [database]
				on_session_closed: mounts.router.on_session_closed
				list_catalog_roles: fn [registry] () ![]pollypg.PgCatalogRole { return cluster_roles(registry) }
				list_catalog_databases: fn [registry, entry, database] () ![]pollypg.PgCatalogDatabase {
					return bound_cluster_database(registry, entry, database)
				}
			}
		})!
		return
	}
	pollypg.serve_pg_databases(mut listener, mounts.router, false)!
}

fn run_meta_databases(options DaemonOptions, secured bool) ! {
	mut registry := pollymeta.open_default()!
	mut daemon_guard := registry.lock_daemon()!
	mut running := false
	defer {
		if running {
			registry.close_daemon_memory() or {}
		}
		registry.unlock_daemon(mut daemon_guard)
	}
	mut catalog := new_daemon_catalog(registry)!
	restored := restore_daemon_memory(mut catalog)!
	if !restored {
		registry.close_daemon_memory()!
	}
	gate := sync.new_rwmutex()
	mut listener := pollypg.listen_pg(options.pg_port) or {
		return error('PostgreSQL listen failed on 127.0.0.1:${options.pg_port}: ${err}')
	}
	defer {
		listener.close() or {}
	}
	start_backup_service(mut catalog, gate)!
	start_http(RepositoryHttpHandler{ request_gate: gate, registry: registry, security: if secured {
		?pollymeta.Registry(registry)
	} else {
		none
	} }, options.http_addr)!
	if restored {
		consume_daemon_memory(registry)!
	}
	running = true
	if secured {
		serve_hub_pg(mut listener, registry, fn [mut catalog, registry] (user_name string, database string) !pollypg.PgDatabaseSession {
			state := registry.read_security()!
			user := state.active_user(user_name) or { return hub_permission_error(err) }
			return catalog.open_session_as(database, user)
		}, gate)!
		return
	}
	open_session := fn [mut catalog] (name string) !pollypg.PgDatabaseSession {
		return catalog.open_session(name)
	}
	pollypg.serve_pg_sessions(mut listener, open_session, false, gate)!
}

fn run_secure_single(options DaemonOptions, registry pollymeta.Registry, default_branch string, mut listener net.TcpListener, factory pollypg.PgConnectionFactory) ! {
	if options.database != '' && registry.is_system_database(options.database) {
		return error('the system Meta database cannot be mounted directly')
	}
	entry := registry.register(options.engine.str(), options.database, default_branch, false)!
	if options.engine == .pollytree {
		start_http(RepositoryHttpHandler{
			root_dir:       entry.location
			default_branch: default_branch
			single_entry:   entry
			security:       registry
		}, options.http_addr)!
	}
	wanted_branch := if options.branch == '' { default_branch } else { options.branch }
	serve_hub_pg(mut listener, registry, fn [registry, entry, factory, default_branch, wanted_branch] (user_name string, database string) !pollypg.PgDatabaseSession {
		user := registry.read_security()!.active_user(user_name) or { return hub_permission_error(err) }
		session := HubSession{ registry: registry, user: user, database: entry }
		session.authorize_pg(vsql.SqlAccess{ operation: 'connect' })!
		mut db := if entry.engine == 'pollytree' {
			pollysql.open_managed(entry.location, default_branch, wanted_branch, user.name)!
		} else {
			factory()!
		}
		configure_hub_session(mut db, session)
		return pollypg.PgDatabaseSession{
			connection: db
			names: [database]
			list_catalog_roles: fn [registry] () ![]pollypg.PgCatalogRole { return cluster_roles(registry) }
			list_catalog_databases: fn [registry, entry, database] () ![]pollypg.PgCatalogDatabase {
				return bound_cluster_database(registry, entry, database)
			}
		}
	})!
}
