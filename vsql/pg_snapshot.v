module vsql

// PgReadSnapshot holds a backend-owned immutable transaction view.
pub interface PgReadSnapshot {
	snapshot_database() string
}

interface PgSnapshotBackend {
mut:
	export_pg_snapshot() !PgReadSnapshot
	import_pg_snapshot(PgReadSnapshot) !
}

fn (mut conn Connection) require_pg_snapshot_transaction() ! {
	conn.require_idle_cursor()!
	if conn.pg_transaction_status() != `T` || !conn.pg_shared_snapshot {
		return error_with_code('shared snapshots require an active repeatable-read, read-only transaction',
			sqlstate_to_int('25001'))
	}
	conn.authorize_access(SqlAccess{ operation: 'query' })!
}

pub fn (mut conn Connection) pg_export_snapshot() !PgReadSnapshot {
	conn.require_pg_snapshot_transaction()!
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		if mut backend is PgSnapshotBackend {
			return backend.export_pg_snapshot()
		}
	}
	return error_with_code('this SQL backend does not support shared snapshots', sqlstate_to_int('0A000'))
}

pub fn (mut conn Connection) pg_import_snapshot(snapshot PgReadSnapshot) ! {
	conn.require_pg_snapshot_transaction()!
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		if mut backend is PgSnapshotBackend {
			backend.import_pg_snapshot(snapshot)!
			return
		}
	}
	return error_with_code('this SQL backend does not support shared snapshots', sqlstate_to_int('0A000'))
}
