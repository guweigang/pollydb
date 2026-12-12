module pollymeta

import os
import rand
import storage
import time

pub fn (entry Database) is_s3_managed_bucket() bool {
	return entry.is_s3() && os.base(entry.location).starts_with('s3-bucket-')
}

pub fn (registry Registry) is_managed_bucket(entry Database) bool {
	return entry.engine == 'pollytree' && !entry.is_system && (entry.is_s3_managed_bucket()
		|| os.dir(os.dir(entry.location)) == os.join_path(registry.root, 'managed-buckets'))
}

// Archive the managed binding while retaining the repository and its history.
pub fn (registry Registry) archive_managed_bucket(expected Database) ! {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	for entry in read_registry_databases(mut db)! {
		if entry.id != expected.id {
			continue
		}
		if entry.state != 'open' || entry.name != expected.name {
			return error_with_code('bucket does not exist', 404)
		}
		if !registry.is_managed_bucket(entry) || entry.location != expected.location {
			return error_with_code('bucket is not managed by S3', 403)
		}
		mut writes := storage.TypedWriteSet.new()
		archived := Database{ ...entry, state: 'archived' }
		writes.put(database_table, archived.id.bytes(), archived.row())
		writes.delete(names_table, archived.id.bytes())
		now := time.utc().unix_nano()
		append_event(mut writes, Change{
			id:          rand.uuid_v4()
			database_id: archived.id
			branch:      archived.default_branch
			operation:   'delete_bucket'
			occurred_at: now
			recorded_at: now
		})
		apply(mut db, writes, 'archive bucket ${entry.name}')!
		return
	}
	return error_with_code('bucket does not exist', 404)
}
