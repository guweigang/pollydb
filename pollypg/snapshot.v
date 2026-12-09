module pollypg

import crypto.rand
import vsql

const pg_snapshot_import_prefix = 'set transaction snapshot '
const pg_snapshot_read_only = 'set transaction isolation level repeatable read, read only'

fn (mut session PgwireSession) clear_snapshot() {
	session.snapshot_token = ''
	session.exported_snapshot = none
	session.snapshot_importable = false
}

fn (mut server PgwireServer) import_snapshot(mut session PgwireSession, mut db vsql.Connection, statement string) !PgwireReply {
	if !session.snapshot_importable {
		return pg_error('25001', 'SET TRANSACTION SNAPSHOT must be called before any query')
	}
	token_literal := statement[pg_snapshot_import_prefix.len..]
	if token_literal.len != 34 || !token_literal.starts_with("'") || !token_literal.ends_with("'") {
		return pg_error('22023', 'invalid snapshot identifier')
	}
	token := token_literal[1..33]
	for _, mut exporter in server.sessions {
		if exporter.snapshot_token == token && exporter.database == session.database {
			mut connection := exporter.handle.connection
			if connection.pg_transaction_status() == `T` {
				if snapshot := exporter.exported_snapshot {
					db.pg_import_snapshot(snapshot)!
					session.snapshot_importable = false
					return PgwireReply{ tag: 'SET' }
				}
			}
		}
	}
	return pg_error('22023', 'invalid or expired snapshot identifier')
}

fn (mut session PgwireSession) export_snapshot(mut db vsql.Connection) !PgwireReply {
	session.snapshot_importable = false
	snapshot := db.pg_export_snapshot()!
	if session.snapshot_token == '' {
		session.snapshot_token = rand.bytes(16)!.hex()
		session.exported_snapshot = snapshot
	}
	return dump_result('pg_export_snapshot', [[session.snapshot_token]])
}
