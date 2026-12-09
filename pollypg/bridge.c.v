module pollypg

import json2
import net
import strconv
import sync
import vsql

$if windows {
	#flag @VMODROOT/build/pgwire/release/polly_pgwire.lib
} $else {
	#flag @VMODROOT/build/pgwire/release/libpolly_pgwire.a
}

#flag windows -lws2_32 -luserenv -lbcrypt -lntdll -lcrypt32 -ladvapi32 -lkernel32 -lsecur32
#flag windows -liphlpapi -lncrypt -lmswsock
#flag darwin -framework Security
#flag darwin -framework CoreFoundation
#flag linux -ldl -lpthread -lm -lrt -lutil

type PgwireEmit = fn (voidptr, voidptr, u64)
type PgwireDispatch = fn (voidptr, voidptr, u64, voidptr, PgwireEmit)

fn C.polly_pgwire_serve(int, voidptr, PgwireDispatch, bool) int
fn C.polly_pgwire_password_verifier(voidptr, u64, voidptr, PgwireEmit) int

fn copy_verifier(output voidptr, bytes voidptr, size u64) {
	mut target := unsafe { &string(output) }
	unsafe {
		*target = (&u8(bytes)).vbytes(int(size)).bytestr().clone()
	}
}

pub fn password_verifier(password string) !string {
	if password.len < 12 || password.len > 1024 {
		return error('password must be between 12 and 1024 bytes')
	}
	mut verifier := ''
	if C.polly_pgwire_password_verifier(password.str, u64(password.len), &verifier, copy_verifier) != 0 {
		return error('could not generate a SCRAM password verifier')
	}
	return verifier
}

struct PgwireCell {
	is_null bool
	value   string
}

struct PgwireRequest {
	operation      string
	session        i64
	database       string
	user           string
	sql            string
	parameter_oids []int
	statement      int
	values         []PgwireCell
}

struct PgwireField {
	name     string
	oid      int
	size     int
	modifier int = -1
}

struct PgwireReply {
	sqlstate       string
	message        string
	statement      int
	parameter_oids []int
	fields         []PgwireField
	rows           [][]PgwireCell
	tag            string
	transaction    string
	verifier       string
	copy_mode      string
}

struct PgwirePrepared {
	oids []int
mut:
	query vsql.PreparedStmt
}

enum PgTableLoadPhase {
	inactive
	begun
	truncated
	copying
	complete
}

struct PgwireSession {
	database string
	user string
	handle   PgDatabaseSession
mut:
	statements            map[int]PgwirePrepared
	next_statement        int
	implicit_transaction  bool
	copy_cursor           ?&vsql.QueryCursor
	copy_insert           ?PgwirePrepared
	copy_owns_transaction bool
	dump_catalog bool
	load_phase PgTableLoadPhase
	load_table vsql.Identifier
	snapshot_importable bool
	snapshot_token string
	exported_snapshot ?vsql.PgReadSnapshot
}

@[heap]
struct PgwireServer {
	open_session  ?PgDatabaseSessionFactory
	authenticated ?PgAuthenticatedSessionFactory
	verifier      ?PgPasswordVerifier
	audit_failure ?PgAuthenticationFailure
	request_gate  ?&sync.RwMutex
mut:
	sessions map[i64]&PgwireSession
}

fn serve_pgwire(mut listener net.TcpListener, open_session PgDatabaseSessionFactory, verbose bool, request_gate ?&sync.RwMutex) ! {
	mut state := &PgwireServer{ open_session: open_session, request_gate: request_gate }
	if C.polly_pgwire_serve(listener.sock.handle, state, pgwire_dispatch, verbose) != 0 {
		return error('pgwire listener failed')
	}
}

fn serve_pgwire_authenticated(mut listener net.TcpListener, open_session PgAuthenticatedSessionFactory, verifier PgPasswordVerifier, audit_failure PgAuthenticationFailure, request_gate ?&sync.RwMutex) ! {
	mut state := &PgwireServer{ request_gate: request_gate, authenticated: open_session, verifier: verifier, audit_failure: audit_failure }
	if C.polly_pgwire_serve(listener.sock.handle, state, pgwire_dispatch, false) != 0 {
		return error('pgwire listener failed')
	}
}

fn pgwire_dispatch(context voidptr, bytes voidptr, size u64, output voidptr, emit PgwireEmit) {
	mut state := unsafe { &PgwireServer(context) }
	reply := state.gated_dispatch(unsafe { (&u8(bytes)).vbytes(int(size)).bytestr() }) or {
		code := err.code()
		state_code := if code >= vsql.sqlstate_to_int('01000') && code <= vsql.sqlstate_to_int('ZZZZZ') {
			vsql.sqlstate_from_int(code)
		} else {
			'XX000'
		}
		PgwireReply{ sqlstate: state_code, message: err.msg() }
	}
	encoded := json2.encode(reply)
	emit(output, encoded.str, u64(encoded.len))
}

fn (mut server PgwireServer) gated_dispatch(message string) !PgwireReply {
	if mut gate := server.request_gate {
		gate.rlock()
		defer { gate.runlock() }
		return server.dispatch(message)
	}
	return server.dispatch(message)
}

fn (mut server PgwireServer) dispatch(message string) !PgwireReply {
	request := json2.decode[PgwireRequest](message)!
	if request.operation == 'auth_mode' {
		return PgwireReply{ tag: if server.authenticated == none { 'trust' } else { 'scram' } }
	}
	if request.operation == 'auth_failure' {
		if audit := server.audit_failure {
			audit(request.user)
		}
		return PgwireReply{}
	}
	if request.operation == 'auth_verifier' {
		source := server.verifier or { return pg_error('28P01', 'password authentication failed') }
		return PgwireReply{ verifier: source(request.user)! }
	}
	if request.operation == 'open' {
		handle := if authenticate := server.authenticated {
			authenticate(request.user, request.database)!
		} else {
			factory := server.open_session or { return error('SQL connection factory is unavailable') }
			factory(request.database)!
		}
		mut db := handle.connection
		configure_pg_database(mut db, request.database, handle) or {
			db.close()
			return err
		}
		server.sessions[request.session] = &PgwireSession{ database: request.database, user: request.user, handle: handle }
		return PgwireReply{}
	}
	mut session := server.sessions[request.session] or {
		if request.operation in ['close', 'forget', 'abort'] {
			return PgwireReply{}
		}
		return pg_error('08003', 'SQL session is closed')
	}
	mut db := session.handle.connection
	match request.operation {
		'close' {
			server.sessions.delete(request.session)
			session.abort_copy(mut db)
			writes := db.committed_write_count()
			db.close()
			if done := session.handle.on_session_closed {
				done(session.database, writes)
			}
		}
		'forget' {
			session.statements.delete(request.statement)
		}
		'abort' {
			session.clear_snapshot()
			session.load_phase = .inactive
			session.abort_copy(mut db)
			db.abort_pg_transaction()
		}
		'sync' {
			return session.sync(mut db)
		}
		'copy_data' {
			session.copy_data(request.values)!
		}
		'copy_finish' {
			reply := session.finish_copy(mut db)!
			if session.load_phase == .copying {
				session.load_phase = .complete
			}
			return reply
		}
		'copy_next' {
			return session.copy_next()
		}
		'query' {
			sql_body := pg_dump_sql_body(request.sql)
			if sql_body.trim(';').trim_space() == '' {
				return PgwireReply{}
			}
			status := db.pg_transaction_status()
			previous_load := session.load_phase
			session.load_phase = .inactive
			if status == `I` {
				db.pg_set_read_only(false)
				session.clear_snapshot()
			}
			if status != `E` {
				normalized := sql_body.fields().join(' ').trim_right(';').trim_space()
				lower := normalized.to_lower()
				if lower == pg_snapshot_read_only {
					if status != `T` || !session.snapshot_importable {
						return pg_error('25001', 'SET TRANSACTION must be called before any query')
					}
					db.pg_set_read_only(true)
					return PgwireReply{ tag: 'SET' }
				}
				if lower.starts_with(pg_snapshot_import_prefix) {
					return server.import_snapshot(mut session, mut db, normalized)
				}
				if lower in ['select pg_catalog.pg_export_snapshot()', 'select pg_export_snapshot()'] {
					return session.export_snapshot(mut db)
				}
				session.snapshot_importable = false
				dump_reply := session.dump_query(mut db, sql_body, normalized, lower)!
				if dump_reply.fields.len > 0 || dump_reply.tag != '' {
					return dump_reply
				}
			}
			copy_statement, copying := vsql.parse_pg_copy_table(sql_body)!
			if copying {
				reply := session.start_copy(mut db, copy_statement)!
				if previous_load == .truncated && copy_statement.matches_load_target(session.load_table) {
					session.load_phase = .copying
				}
				return reply
			}
			mut query := db.prepare(pg_simple_query(vsql.pg_restore_ddl_sql(sql_body, session.dump_catalog)!))!
			command := query.pg_transaction_command()
			if status == `T` && previous_load == .complete && command == .commit {
				db.pg_mark_table_load(session.load_table)!
			}
			reply := session.execute(mut db, mut query, {}, false)!
			if command == .begin && status == `I` {
				session.load_phase = .begun
				session.snapshot_importable = true
			} else if command in [.commit, .rollback] {
				session.clear_snapshot()
			} else if previous_load == .begun {
				if table := query.pg_truncate_table() {
					session.load_phase = .truncated
					session.load_table = table
				}
			}
			return reply
		}
		'prepare' {
			session.snapshot_importable = false
			session.load_phase = .inactive
			return session.prepare(mut db, request)
		}
		'execute' {
			session.snapshot_importable = false
			session.load_phase = .inactive
			mut prepared := session.statements[request.statement] or {
				return pg_error('26000', 'SQL prepared statement is closed')
			}
			if request.values.len != prepared.oids.len {
				return pg_error('08P01', 'incorrect number of PostgreSQL parameters')
			}
			mut values := []vsql.Value{cap: prepared.oids.len}
			for i, oid in prepared.oids {
				values << pgwire_value(oid, request.values[i])!
			}
			reply := session.execute(mut db, mut prepared.query, vsql.pg_parameters(values), true)!
			if db.pg_transaction_status() == `I` {
				session.clear_snapshot()
			}
			return reply
		}
		else {
			return error('unknown pgwire bridge operation')
		}
	}
	return PgwireReply{}
}

// The first extended Execute opens a transaction, which remains active until
// Sync unless SQL has taken ownership of it with BEGIN.
fn (mut session PgwireSession) execute(mut db vsql.Connection, mut query vsql.PreparedStmt, params map[string]vsql.Value, extended bool) !PgwireReply {
	command := query.pg_transaction_command()
	status := db.pg_transaction_status()
	match command {
		.begin {
			if status == `T` {
				session.implicit_transaction = false
				return PgwireReply{ tag: 'START TRANSACTION' }
			}
		}
		.commit, .rollback {
			session.implicit_transaction = false
			if status == `I` && !query.has_commit_message() {
				return PgwireReply{ tag: if command == .commit { 'COMMIT' } else { 'ROLLBACK' } }
			}
			if command == .commit && status == `E` {
				db.query('ROLLBACK')!
				return PgwireReply{ tag: 'ROLLBACK' }
			}
		}
		.ordinary {
			if extended && status == `I` {
				db.query('BEGIN')!
				session.implicit_transaction = true
			}
		}
		.savepoint {
			if session.implicit_transaction {
				return pg_error('25P01', 'savepoint statements require an explicit transaction block')
			}
		}
		.standalone {}
	}
	mut result := query.query(params)!
	return pgwire_result(mut result, query)
}

fn (mut session PgwireSession) sync(mut db vsql.Connection) !PgwireReply {
	if session.implicit_transaction {
		session.implicit_transaction = false
		status := db.pg_transaction_status()
		if status != `I` {
			db.query(if status == `E` { 'ROLLBACK' } else { 'COMMIT' }) or {
				db.query('ROLLBACK')!
				return err
			}
		}
	}
	return PgwireReply{ transaction: db.pg_transaction_status().ascii_str() }
}

fn (mut session PgwireSession) prepare(mut db vsql.Connection, request PgwireRequest) !PgwireReply {
	mut query, count := db.prepare_pg(pg_simple_query(request.sql))!
	if request.parameter_oids.len > count {
		return pg_error('08P01', 'too many PostgreSQL parameter types')
	}
	mut oids := []int{len: count}
	mut missing := []bool{len: count}
	mut values := []vsql.Value{cap: count}
	for i in 0 .. count {
		oids[i] = request.parameter_oids[i] or { 0 }
		missing[i] = oids[i] == 0
		values << vsql.new_null_value(pgwire_sql_type(oids[i])!)
	}
	hints := query.infer_pg_parameter_wire_types(values, missing)!
	for i, unknown in missing {
		if unknown {
			if typ := hints[i] {
				oids[i] = pg_wire_oid(typ)
				values[i] = vsql.new_null_value(typ.typ)
			} else {
				oids[i] = 25
			}
		}
	}
	columns := query.describe_query(vsql.pg_parameters(values))!
	session.next_statement++
	session.statements[session.next_statement] = PgwirePrepared{ oids: oids, query: query }
	return PgwireReply{
		statement:      session.next_statement
		parameter_oids: oids
		fields:         pgwire_fields(columns)
	}
}

fn pgwire_sql_type(oid int) !vsql.SQLType {
	return match oid {
		0, 19, 25, 1043 { .is_varchar }
		16 { .is_boolean }
		20, 26 { .is_bigint }
		21 { .is_smallint }
		23 { .is_integer }
		700 { .is_real }
		701 { .is_double_precision }
		1042 { .is_character }
		1700 { .is_numeric }
		1082 { .is_date }
		1083 { .is_time_without_time_zone }
		1266 { .is_time_with_time_zone }
		1114 { .is_timestamp_without_time_zone }
		1184 { .is_timestamp_with_time_zone }
		else { pg_error('0A000', 'unsupported PostgreSQL parameter type OID ${oid}') }
	}
}

fn pgwire_value(oid int, cell PgwireCell) !vsql.Value {
	typ := pgwire_sql_type(oid)!
	if cell.is_null {
		return vsql.new_null_value(typ)
	}
	return match typ {
		.is_boolean { vsql.new_boolean_value(cell.value == 'true') }
		.is_smallint { vsql.new_smallint_value(i16(strconv.parse_int(cell.value, 10, 16)!)) }
		.is_integer { vsql.new_integer_value(int(strconv.parse_int(cell.value, 10, 32)!)) }
		.is_bigint { vsql.new_bigint_value(strconv.parse_int(cell.value, 10, 64)!) }
		.is_numeric { vsql.new_numeric_value(cell.value) }
		.is_date { vsql.new_date_value(cell.value)! }
		.is_time_without_time_zone { vsql.new_time_value(cell.value)! }
		.is_time_with_time_zone { vsql.new_timetz_value(cell.value)! }
		.is_timestamp_without_time_zone { vsql.new_timestamp_value(cell.value)! }
		.is_timestamp_with_time_zone { vsql.new_timestamptz_value(cell.value)! }
		.is_character { vsql.new_character_value(cell.value) }
		.is_real { vsql.new_real_value(f32(strconv.atof64(cell.value)!)) }
		.is_double_precision { vsql.new_double_precision_value(strconv.atof64(cell.value)!) }
		else { vsql.new_varchar_value(cell.value) }
	}
}

fn pgwire_fields(columns []vsql.Column) []PgwireField {
	mut fields := []PgwireField{cap: columns.len}
	for column in columns {
		typ := column.typ
		oid := pg_wire_oid(typ)
		size := match oid {
			16, 18 { 1 }
			21 { 2 }
			23, 26, 700, 1082 { 4 }
			19 { 64 }
			20, 701, 1083, 1114, 1184 { 8 }
			1266 { 12 }
			else { -1 }
		}
		modifier := if oid == 1700 && typ.size > 0 {
			((typ.size << 16) | (int(typ.scale) & 2047)) + 4
		} else if oid in [1042, 1043] && typ.size > 0 {
			typ.size + 4
		} else {
			-1
		}
		label := if typ.pg_catalog_label {
			column.name.sub_entity_name.to_lower()
		} else {
			column.name.sub_entity_name
		}
		fields << PgwireField{ name: label, oid: oid, size: size, modifier: modifier }
	}
	return fields
}

fn pgwire_result(mut result vsql.Result, prepared ?vsql.PreparedStmt) !PgwireReply {
	if result.command_tag != '' {
		return PgwireReply{ tag: pg_normalize_command_tag(result.command_tag) }
	}
	mut rows := [][]PgwireCell{}
	for row in result {
		mut cells := []PgwireCell{cap: result.columns.len}
		for column in result.columns {
			cells << pgwire_result_cell(row.get(column.name.sub_entity_name)!, pg_wire_oid(column.typ))!
		}
		rows << cells
	}
	tag := if stmt := prepared { stmt.pg_row_command_tag(rows.len) } else { 'SELECT ${rows.len}' }
	return PgwireReply{ tag: tag, fields: pgwire_fields(result.columns), rows: rows }
}

fn pgwire_result_cell(value vsql.Value, oid int) !PgwireCell {
	return PgwireCell{
		is_null: value.is_null
		value:   if value.is_null {
			''
		} else if oid == 1700 {
			value.fixed_point_text()
		} else if oid in [1082, 1083, 1114, 1184, 1266] {
			value.temporal_text()!
		} else {
			value.str()
		}
	}
}

fn pg_error(state string, message string) IError {
	return error_with_code(message, vsql.sqlstate_to_int(state))
}

fn pg_wire_oid(typ vsql.Type) int {
	return if typ.pg_oid != 0 { typ.pg_oid } else { pg_type_oid(typ.typ) }
}

fn pg_type_oid(typ vsql.SQLType) int {
	return match typ {
		.is_boolean { 16 }
		.is_bigint { 20 }
		.is_smallint { 21 }
		.is_integer { 23 }
		.is_real { 700 }
		.is_double_precision { 701 }
		.is_character { 1042 }
		.is_varchar { 1043 }
		.is_date { 1082 }
		.is_time_without_time_zone { 1083 }
		.is_timestamp_without_time_zone { 1114 }
		.is_timestamp_with_time_zone { 1184 }
		.is_time_with_time_zone { 1266 }
		.is_numeric, .is_decimal { 1700 }
	}
}

fn pg_normalize_command_tag(tag string) string {
	parts := tag.split(' ')
	if parts.len == 2 && parts[0] == 'INSERT' {
		return 'INSERT 0 ${parts[1]}'
	}
	return tag
}
