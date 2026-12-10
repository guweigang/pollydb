module pollypg

import crypto.rand
import vsql

const pg_snapshot_import_prefix = 'set transaction snapshot '
const pg_snapshot_read_only = 'set transaction isolation level repeatable read, read only'

struct PgwireExportedSnapshot {
	database string
	data     vsql.PgReadSnapshot
}

fn (mut server PgwireServer) clear_snapshot(mut session PgwireSession) {
	if session.snapshot_token != '' {
		mut mutex := server.mutex
		mutex.@lock()
		server.snapshots.delete(session.snapshot_token)
		mutex.unlock()
	}
	session.snapshot_token = ''
	session.snapshot_importable = false
}

fn (server &PgwireServer) get_snapshot(token string, database string) ?vsql.PgReadSnapshot {
	mut mutex := server.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	entry := server.snapshots[token] or { return none }
	if entry.database != database {
		return none
	}
	return entry.data
}

fn (mut server PgwireServer) import_snapshot(mut session PgwireSession, mut db vsql.Connection, statement string) !PgwireReply {
	if !session.snapshot_importable {
		return pg_error('25001', 'SET TRANSACTION SNAPSHOT must be called before any query')
	}
	token_literal := statement[pg_snapshot_import_prefix.len..]
	if token_literal.len != 34 || !token_literal.starts_with("'") || !token_literal.ends_with("'") {
		return pg_error('22023', 'invalid snapshot identifier')
	}
	snapshot := server.get_snapshot(token_literal[1..33], session.database) or {
		return pg_error('22023', 'invalid or expired snapshot identifier')
	}
	db.pg_import_snapshot(snapshot)!
	session.snapshot_importable = false
	return PgwireReply{ tag: 'SET' }
}

fn (mut server PgwireServer) export_snapshot(mut session PgwireSession, mut db vsql.Connection) !PgwireReply {
	session.snapshot_importable = false
	snapshot := db.pg_export_snapshot()!
	if session.snapshot_token == '' {
		session.snapshot_token = rand.bytes(16)!.hex()
		mut mutex := server.mutex
		mutex.@lock()
		server.snapshots[session.snapshot_token] = PgwireExportedSnapshot{session.database, snapshot}
		mutex.unlock()
	}
	return dump_result('pg_export_snapshot', [[session.snapshot_token]])
}
