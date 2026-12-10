module pollysql

import storage
import vsql

@[heap]
struct PollyReadSnapshot {
	tx        storage.TransactionSession
	sequences []vsql.Sequence
}

fn (snapshot PollyReadSnapshot) snapshot_database() string {
	return snapshot.tx.root_dir
}

fn (mut backend PollyBackend) export_pg_snapshot() !vsql.PgReadSnapshot {
	if snapshot := backend.shared_snapshot {
		return snapshot
	}
	if !backend.active || backend.read_only || backend.tx.has_changes() || backend.branch_change != none {
		return error_with_code('cannot export a transaction with staged changes',
			vsql.sqlstate_to_int('25001'))
	}
	snapshot := &PollyReadSnapshot{
		tx:        backend.tx.snapshot_for_savepoint()
		sequences: backend.tx.sql_sequences()!.map(sql_sequence(it))
	}
	backend.shared_snapshot = snapshot
	return snapshot
}

fn (mut backend PollyBackend) import_pg_snapshot(snapshot vsql.PgReadSnapshot) ! {
	if snapshot is PollyReadSnapshot {
		if snapshot.snapshot_database() == backend.tx.root_dir
			&& snapshot.tx.branch_name == backend.tx.branch_name {
			backend.tx = snapshot.tx.snapshot_for_savepoint()
			backend.shared_snapshot = &snapshot
			return
		}
	}
	return error_with_code('snapshot belongs to another database or branch', vsql.sqlstate_to_int('22023'))
}
