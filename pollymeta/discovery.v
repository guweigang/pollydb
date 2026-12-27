module pollymeta

import os

// connectable_databases returns the public names of registered durable databases
// that are still present. Historical entries reserve their names so an old name
// cannot silently be reused by a different database.
pub fn (registry Registry) connectable_databases() !map[string]Database {
	mut result := map[string]Database{}
	for entry in registry.databases()! {
		if entry.connection_name != '' && registry.is_durable(entry) {
			result[entry.connection_name] = entry
		}
	}
	return result
}

// Authenticated PG sessions already use the published security snapshot.
// Resolve a new pool connection from that same catalog, without taking
// the registry writer lock held by an audit-only commit.
pub fn (registry Registry) pg_connection_database(name string) !Database {
	for row in registry.catalog_databases()! {
		entry := row.registered
		if !entry.is_system && entry.connection_name != '' && entry.connection_name == name
			&& registry.is_durable(entry) {
			return entry
		}
	}
	return Database{}
}

fn (registry Registry) with_connection_names(entries []Database) ![]Database {
	mut counts := map[string]int{}
	mut reserved := {
		maintenance_database: true
	}
	memory_live := entries.any(it.engine == 'memory' && it.name != '' && it.state == 'open')
		&& registry.daemon_is_running()
	mut durable := []bool{len: entries.len}
	for i, entry in entries {
		if entry.state == 'archived' {
			continue
		}
		durable[i] = registry.is_durable(entry)
		if entry.name != '' && (durable[i] || (memory_live && entry.state == 'open')) {
			reserved[entry.name] = true
		}
		if !durable[i] {
			continue
		}
		preferred := preferred_database_name(entry)
		if preferred != '' {
			counts[preferred]++
		}
		stable := stable_database_name(entry)
		if stable in reserved {
			return error('conflicting database identities in Meta')
		}
		reserved[stable] = true
	}
	mut result := []Database{cap: entries.len}
	for i, entry in entries {
		if entry.engine == 'memory' && entry.name != '' && entry.state == 'open' {
			result << Database{
				...entry
				state:           if memory_live { 'open' } else { 'closed' }
				connection_name: if memory_live { entry.name } else { '' }
			}
			continue
		}
		if !durable[i] || entry.state != 'open' || !database_present(entry) {
			result << entry
			continue
		}
		preferred := preferred_database_name(entry)
		name := if entry.name != '' {
			entry.name
		} else if counts[preferred] == 1 && preferred !in reserved {
			preferred
		} else {
			stable_database_name(entry)
		}
		result << Database{
			...entry
			connection_name: name
		}
	}
	return result
}

fn (registry Registry) is_durable(entry Database) bool {
	return entry.engine in ['pollytree', 'file'] && entry.location != '' && entry.id.len >= 32
		&& !registry.is_system_database(entry.location)
}

fn preferred_database_name(entry Database) string {
	mut name := os.base(entry.location)
	if entry.engine == 'file' && name.ends_with('.pollydb') {
		name = name[..name.len - '.pollydb'.len]
	}
	return if valid_database_name(name) { name } else { '' }
}

fn stable_database_name(entry Database) string {
	return 'db_${entry.id[..32]}'
}

fn database_present(entry Database) bool {
	if entry.is_s3() {
		return true
	}
	if entry.engine == 'file' {
		return os.is_file(entry.location)
	}
	meta := os.join_path(entry.location, '.pollydb')
	return os.is_file(os.join_path(meta, 'repo.meta'))
		|| os.is_file(os.join_path(meta, 'catalog.meta'))
}
