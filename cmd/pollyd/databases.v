module main

import os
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
		repositories: repositories
	}
}

fn run_named_databases(options DaemonOptions) ! {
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
		start_http(RepositoryHttpHandler{ repositories: mounts.repositories }, options.http_addr)!
	}
	pollypg.serve_pg_databases(mut listener, mounts.router, false)!
}

fn run_meta_databases(options DaemonOptions) ! {
	mut registry := pollymeta.open_default()!
	mut daemon_guard := registry.lock_daemon()!
	defer {
		registry.close_daemon_memory() or {}
		registry.unlock_daemon(mut daemon_guard)
	}
	registry.close_daemon_memory()!
	mut catalog := new_daemon_catalog(registry)!
	mut listener := pollypg.listen_pg(options.pg_port) or {
		return error('PostgreSQL listen failed on 127.0.0.1:${options.pg_port}: ${err}')
	}
	defer {
		listener.close() or {}
	}
	start_http(RepositoryHttpHandler{ registry: registry }, options.http_addr)!
	open_session := fn [mut catalog] (name string) !pollypg.PgDatabaseSession {
		return catalog.open_session(name)
	}
	pollypg.serve_pg_sessions(mut listener, open_session, false)!
}
