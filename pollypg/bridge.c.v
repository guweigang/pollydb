module pollypg

import json2
import net
import strconv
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

struct PgwireCell {
	is_null bool
	value   string
}

struct PgwireRequest {
	operation      string
	session        i64
	database       string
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
}

struct PgwirePrepared {
	oids []int
mut:
	query vsql.PreparedStmt
}

struct PgwireSession {
	database string
	handle   PgDatabaseSession
mut:
	statements           map[int]PgwirePrepared
	next_statement       int
	implicit_transaction bool
}

@[heap]
struct PgwireServer {
	open_session PgDatabaseSessionFactory @[required]
mut:
	sessions map[i64]&PgwireSession
}

fn serve_pgwire(mut listener net.TcpListener, open_session PgDatabaseSessionFactory, verbose bool) ! {
	mut state := &PgwireServer{ open_session: open_session }
	if C.polly_pgwire_serve(listener.sock.handle, state, pgwire_dispatch, verbose) != 0 {
		return error('pgwire listener failed')
	}
}

fn pgwire_dispatch(context voidptr, bytes voidptr, size u64, output voidptr, emit PgwireEmit) {
	mut state := unsafe { &PgwireServer(context) }
	reply := state.dispatch(unsafe { (&u8(bytes)).vbytes(int(size)).bytestr() }) or {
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

fn (mut server PgwireServer) dispatch(message string) !PgwireReply {
	request := json2.decode[PgwireRequest](message)!
	if request.operation == 'open' {
		handle := server.open_session(request.database)!
		mut db := handle.connection
		configure_pg_database(mut db, request.database, handle) or {
			db.close()
			return err
		}
		server.sessions[request.session] = &PgwireSession{ database: request.database, handle: handle }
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
			db.abort_pg_transaction()
		}
		'sync' {
			return session.sync(mut db)
		}
		'query' {
			mut query := db.prepare(pg_simple_query(request.sql))!
			return session.execute(mut db, mut query, {}, false)
		}
		'prepare' {
			return session.prepare(mut db, request)
		}
		'execute' {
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
			return session.execute(mut db, mut prepared.query, vsql.pg_parameters(values), true)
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
			if status == `I` {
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
	hints := query.infer_pg_parameter_types(values, missing)!
	for i, unknown in missing {
		if unknown {
			if typ := hints[i] {
				oids[i] = pg_type_oid(typ)
				values[i] = vsql.new_null_value(typ)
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
		0, 25, 1043 { .is_varchar }
		16 { .is_boolean }
		20 { .is_bigint }
		21 { .is_smallint }
		23 { .is_integer }
		700 { .is_real }
		701 { .is_double_precision }
		1042 { .is_character }
		1700 { .is_numeric }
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
		oid := pg_type_oid(typ.typ)
		size := match oid {
			16 { 1 }
			21 { 2 }
			23, 700, 1082 { 4 }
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
		fields << PgwireField{ name: column.name.sub_entity_name, oid: oid, size: size, modifier: modifier }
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
			value := row.get(column.name.sub_entity_name)!
			oid := pg_type_oid(column.typ.typ)
			cells << PgwireCell{
				is_null: value.is_null
				value:   if value.is_null {
					''
				} else if oid == 1700 {
					value.fixed_point_text()
				} else {
					value.str()
				}
			}
		}
		rows << cells
	}
	tag := if stmt := prepared { stmt.pg_row_command_tag(rows.len) } else { 'SELECT ${rows.len}' }
	return PgwireReply{ tag: tag, fields: pgwire_fields(result.columns), rows: rows }
}

fn pg_error(state string, message string) IError {
	return error_with_code(message, vsql.sqlstate_to_int(state))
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
