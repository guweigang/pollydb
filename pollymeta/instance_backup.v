module pollymeta

import os
import storage

pub type BackupCapture = fn ([]Database) !

// with_backup_registry freezes Meta writes and supplies the raw database identities.
pub fn (registry Registry) with_backup_registry(capture BackupCapture) ! {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	registry.flush_audit_locked()!
	mut db := registry.open_store()!
	entries := read_registry_databases(mut db) or {
		db.close_without_checkpoint()
		return err
	}
	db.close_without_checkpoint()
	capture(entries)!
}

// relocate_backup updates the staged copy only. Existing IDs and history refer
// to the same database rows even when their physical paths change.
pub fn (registry Registry) relocate_backup(locations map[string]string) ! {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	mut writes := storage.TypedWriteSet.new()
	for id, location in locations {
		entry, found := registered_database(mut db, id)!
		if !found || entry.is_system || entry.engine !in ['pollytree', 'file'] || !os.is_abs_path(location) {
			return error('invalid database location in restored Meta')
		}
		updated := Database{ ...entry, location: location }
		writes.put(database_table, id.bytes(), updated.row())
	}
	apply(mut db, writes, 'relocate restored databases')!
}

pub fn (registry Registry) backup_daemon_running() bool {
	return registry.daemon_is_running()
}
