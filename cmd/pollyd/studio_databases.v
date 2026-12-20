module main

import os
import pollypg
import pollyhub
import pollymeta
import storage
import time

// Named servers expose only their explicit mounts and databases created
// through their own Studio management connection. Bind the immutable Meta ID
// so that a later database with the same name cannot inherit a mount.
fn create_studio_database(registry pollymeta.Registry, user pollyhub.User, dir string, names []string, name string, engine string, manager &ManagedBlobs, local_only bool) ! {
	if !user.sysadmin || dir == '' || engine != 'pollytree' || name in names {
		return error('database unavailable for Studio creation')
	}
	os.mkdir_all(dir)!
	author := user.name
	entry := registry.create_managed_database_owned(name, engine, user.id, fn [author] (location string) ! {
		mut db := storage.PersistentDatabase.init(location, 'main')!
		defer { db.close() or {} }
		// A non-row marker gives a schema-only database a common ancestor
		// before the very first fork. No user table or file is created.
		tree := storage.Tree.build([storage.KVPair{'\x00pollydb/format'.bytes(), '1'.bytes()}], storage.ChunkConfig.default())!
		db.commit_to_branch('main', tree, storage.CommitMeta{author, 'Initialize database', time.utc().unix()})!
	},manager.namespace(local_only)!)!
	manager.mount(entry)!
}

fn studio_database(registry pollymeta.Registry, dir string, name string) ?pollymeta.Database {
	if dir == '' || !pollymeta.valid_database_name(name) {
		return none
	}
	entries := registry.connectable_databases() or { return none }
	entry := entries[name] or { return none }
	if entry.engine != 'pollytree' || entry.name != name || entry.is_s3() {
		return none
	}
	if !registry.is_managed_database(entry) {
		return none
	}
	return entry
}

// Reuse the permission-filtered Meta snapshot behind pg_database, but
// expose only this named listener's explicit and Studio-managed mounts.
fn named_catalog(registry pollymeta.Registry, mounts MountedDatabases, dir string, actor pollyhub.User) ![]pollypg.PgCatalogDatabase {
	mut rows := []pollypg.PgCatalogDatabase{}
	for row in registry.catalog_databases_for(actor)! {
		entry := row.registered
		if entry.is_system {
			if actor.sysadmin && pollymeta.maintenance_database !in mounts.router.names {
				rows << pollypg.PgCatalogDatabase{ oid: row.oid, owner_oid: row.owner_oid, name: pollymeta.maintenance_database, allowconn: true }
			}
			continue
		}
		mut explicit := false
		for alias, mount in mounts.entries {
			if mount.id != entry.id { continue }
			explicit = true
			rows << pollypg.PgCatalogDatabase{ oid: row.oid, owner_oid: row.owner_oid, name: alias, allowconn: true, connect_roles: row.connect_roles }
		}
		if explicit || dir == '' || entry.engine != 'pollytree' || entry.is_s3() || entry.name == '' || entry.name != row.name || entry.name in mounts.entries || entry.state != 'open' {
			continue
		}
		if registry.is_managed_database(entry) {
			rows << pollypg.PgCatalogDatabase{ oid: row.oid, owner_oid: row.owner_oid, name: entry.name, allowconn: true, connect_roles: row.connect_roles }
		}
	}
	rows.sort(a.name < b.name)
	return rows
}
