module main

import net
import os
import os.filelock
import sync
import pollypg
import pollyhub
import storage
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
	s3_mounts    map[string]S3Mount
}

fn parse_named_database(argument string) !NamedDatabase {
	parts := argument.split_nth('=', 2)
	if parts.len != 2 || parts[0] == '' || parts[0].len > 63 {
		return error('expected --db NAME=ENGINE[:PATH]')
	}
	target := parts[1].split_nth(':', 2)
	return new_named_database(parts[0], target[0], if target.len == 2 { target[1] } else { '' },
		target.len == 2, os.getwd())
}

fn new_named_database(name string, engine_name string, path string, has_path bool, base string) !NamedDatabase {
	if !pollymeta.valid_database_name(name) {
		return error('invalid database name: ${name}')
	}
	engine := pollysql.parse_engine(engine_name)!
	if engine == .memory && has_path {
		return error('memory database ${name} does not take a path')
	}
	if has_path && path == '' {
		return error('database ${name} has an empty path')
	}
	return NamedDatabase{
		name:     name
		engine:   engine
		location: resolve_daemon_path(base, path)
	}
}

fn mount_named_databases(configs []NamedDatabase, registry ?pollymeta.Registry, s3_options ...S3Options) !MountedDatabases {
	mut factories := map[string]pollypg.PgConnectionFactory{}
	mut repositories := map[string]RepositoryEndpoint{}
	mut entries := map[string]pollymeta.Database{}
	s3_config := s3_options[0] or { S3Options{} }
	s3_mounts := if meta := registry { load_s3_mounts(s3_config, configs, meta)! } else { map[string]S3Mount{} }
	for cfg in configs {
		if cfg.engine == .pollytree && s3_config.selects(cfg.name) {
			if mount := s3_mounts[cfg.name] {
				factories[cfg.name] = fn [mount] () !&vsql.Connection { return mount.open('') }
				entries[cfg.name] = mount.entry
			}
			continue
		}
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
		s3_mounts:    s3_mounts
	}
}

// Named deployments keep data mounts explicit. Use a per-connection memory
// catalog for administration. Studio can add durable mounts only.
fn named_management_session(registry pollymeta.Registry, user pollyhub.User, dir string, mounts MountedDatabases, manager &ManagedBlobs) !pollypg.PgDatabaseSession {
	names := mounts.router.names
	if !user.sysadmin {
		audit_hub(registry, user.name, '', '', 'login', 'pg', false)!
		return hub_permission_error(error('system administrator privileges are required'))
	}
	audit_hub(registry, user.name, '', '', 'login', 'pg', true)!
	mut memory := storage.MemoryDatabase.new('main')!
	mut db := pollysql.open_memory(mut memory, 'main')!
	configure_hub_session(mut db, HubSession{ registry: registry, user: user, database: none, aliases:mounts.entries })
	if dir != '' {
		db.set_mount_database_handler(fn [registry,user,dir,mounts,manager] (action string,name string) ! {
			service := InstanceService{registry,dir,mounts,manager}
			service.bind(action,name,user.name,'')!
		})
		db.set_create_database_handler(fn [registry, user, dir, names, manager] (name string, engine string) ! {
			create_studio_database(registry, user, dir, names, name, engine, manager, false)!
		})
	}
	return pollypg.PgDatabaseSession{
		connection: db
		names: [pollymeta.maintenance_database]
		list_catalog_databases: fn [registry,mounts,dir,user] () ![]pollypg.PgCatalogDatabase {
			return named_catalog(registry,mounts,dir,user)
		}
		list_catalog_roles: fn [registry] () ![]pollypg.PgCatalogRole { return cluster_roles(registry) }
		lookup_catalog_role: fn [registry] (oid i64) !(string, bool) { return registry.catalog_role_name(oid) }
	}
}

fn run_named_databases(options DaemonOptions, secured bool) ! {
	mut registry := pollymeta.open_default() or {
		eprintln('pollyd: Meta registry unavailable: ${err}')
		pollymeta.Registry{}
	}
	mut lease := ?filelock.FileLock(none)
	if options.studio.state_dir != '' {
		lease = registry.lock_daemon()!
	}
	defer {
		if mut guard := lease { registry.unlock_daemon(mut guard) }
	}
	if secured {
		registry.start_audit()!
	}
	defer { registry.stop_audit() }
	mounts := mount_named_databases(options.databases, if registry.root == '' {
		?pollymeta.Registry(none)
	} else {
		?pollymeta.Registry(registry)
	}, options.s3)!
	mut listener := pollypg.listen_pg(options.pg_port) or {
		return error('PostgreSQL listen failed on 127.0.0.1:${options.pg_port}: ${err}')
	}
	defer {
		listener.close() or {}
	}
	management_enabled := secured && !options.databases.any(it.name == pollymeta.maintenance_database)
	dir := if management_enabled && options.studio.state_dir != '' {
		os.join_path(options.studio.state_dir, 'database-mounts')
	} else { '' }
	manager := &ManagedBlobs{config: options.blob_store}
	if dir != '' {
		for _, entry in managed_entries(registry, dir, mounts.entries)! {
			manager.mount(entry)!
		}
	}
	if dir != '' {
		service := InstanceService{registry,dir,mounts,manager}
		service.start()!
	}
	if dir != '' || mounts.repositories.len > 0 || options.s3.peer_name != '' {
		start_http(RepositoryHttpHandler{ studio: options.studio, managed_dir: dir, repositories: mounts.repositories, entries: mounts.entries, s3_config: options.s3, security: if secured {
			?pollymeta.Registry(registry)
		} else {
			none
		} }, options.http_addr)!
	}
	start_s3_api(S3ApiHandler{
		config: options.s3_api
		registry: registry
		entries: mounts.entries
		managed_dir: dir
		mounts: mounts.s3_mounts
	})!
	if secured {
		serve_hub_pg(mut listener, registry, fn [registry, mounts, management_enabled, dir, manager] (user_name string, database string) !pollypg.PgDatabaseSession {
			user := registry.read_security()!.active_user(user_name) or { return hub_permission_error(err) }
			if management_enabled && database == pollymeta.maintenance_database {
				return named_management_session(registry, user, dir, mounts, manager)
			}
			entry := mounts.entries[database] or {
				studio_database(registry, dir, database) or { return error_with_code('unknown database', vsql.sqlstate_to_int('3D000')) }
			}
			session := HubSession{ registry: registry, user: user, database: entry, aliases:mounts.entries }
			session.authorize_pg(vsql.SqlAccess{ operation: 'connect' })!
			mut db := if mount := mounts.s3_mounts[database] {
				mount.open(user.name)!
			} else if entry.engine == 'pollytree' {
				branch := detect_default_branch(entry.location)
				pollysql.open_managed(entry.location, branch, branch, user.name)!
			} else {
				mounts.router.open_database(database)!
			}
			configure_hub_session(mut db, session)
			return pollypg.PgDatabaseSession{
				connection: db
				names: [database]
				on_session_closed: fn [registry, entry] (_ string, writes i64) {
					if writes > 0 {
						registry.finish_sql(entry, entry.default_branch, writes) or { eprintln('pollyd: Meta history update failed: ${err}') }
					}
				}
				list_catalog_roles: fn [registry] () ![]pollypg.PgCatalogRole { return cluster_roles(registry) }
				lookup_catalog_role: fn [registry] (oid i64) !(string, bool) { return registry.catalog_role_name(oid) }
				list_catalog_databases: fn [registry, mounts, dir, user] () ![]pollypg.PgCatalogDatabase {
					return named_catalog(registry, mounts, dir, user)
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
	if secured {
		registry.start_audit()!
	}
	defer { registry.stop_audit() }
	mut catalog := new_daemon_catalog(registry)!
	catalog.s3_config = options.s3
	catalog.s3_mounts = load_s3_mounts(options.s3, [], registry)!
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
	start_http(RepositoryHttpHandler{ studio: options.studio, request_gate: gate, registry: registry, s3_config: options.s3, security: if secured {
		?pollymeta.Registry(registry)
	} else {
		none
	} }, options.http_addr)!
	start_s3_api(S3ApiHandler{
		config: options.s3_api
		registry: registry
		discover: true
		backend_config: options.s3
		mounts: catalog.s3_mounts
		gate: gate
	})!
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

fn run_secure_single(options DaemonOptions, mut registry pollymeta.Registry, default_branch string, mut listener net.TcpListener, factory pollypg.PgConnectionFactory) ! {
	if options.database != '' && registry.is_system_database(options.database) {
		return error('the system Meta database cannot be mounted directly')
	}
	entry := registry.register(options.engine.str(), options.database, default_branch, false)!
	registry.start_audit()!
	defer { registry.stop_audit() }
	if options.engine == .pollytree {
		start_http(RepositoryHttpHandler{
			studio: options.studio
			root_dir:       entry.location
			default_branch: default_branch
			single_entry:   entry
			security:       registry
		}, options.http_addr)!
	}
	start_s3_api(S3ApiHandler{
		config: options.s3_api
		registry: registry
		entries: {entry.connection_name: entry}
	})!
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
			lookup_catalog_role: fn [registry] (oid i64) !(string, bool) { return registry.catalog_role_name(oid) }
			list_catalog_databases: fn [registry, entry, database] () ![]pollypg.PgCatalogDatabase {
				return bound_cluster_database(registry, entry, database)
			}
		}
	})!
}
