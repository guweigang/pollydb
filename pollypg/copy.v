module pollypg

import vsql

fn (mut session PgwireSession) start_copy(mut db vsql.Connection, spec vsql.PgCopyTable) !PgwireReply {
	if db.pg_transaction_status() == `E` {
		return pg_error('25P02', 'current transaction is aborted')
	}
	if !spec.from_stdin {
		mut cursor := db.query_cursor(spec.select_sql())!
		session.copy_cursor = cursor
		return PgwireReply{ copy_mode: 'out', fields: pgwire_fields(cursor.columns) }
	}
	session.copy_owns_transaction = db.pg_transaction_status() == `I`
	if session.copy_owns_transaction {
		db.query('BEGIN')!
	}
	stmt, columns := db.prepare_pg_copy_insert(spec)!
	fields := pgwire_fields(columns)
	session.copy_insert = PgwirePrepared{ query: stmt, oids: fields.map(it.oid) }
	return PgwireReply{ copy_mode: 'in', fields: fields }
}

fn (mut session PgwireSession) copy_data(cells []PgwireCell) ! {
	mut insert := session.copy_insert or { return pg_error('08P01', 'no COPY FROM in progress') }
	if cells.len != insert.oids.len {
		return pg_error('22P04', 'wrong number of columns in COPY data')
	}
	mut values := []vsql.Value{cap: cells.len}
	for i, cell in cells {
		values << pgwire_value(insert.oids[i], cell) or { return pg_error('22P02', err.msg()) }
	}
	insert.query.query(vsql.pg_parameters(values))!
}

fn (mut session PgwireSession) copy_next() !PgwireReply {
	mut cursor := session.copy_cursor or { return pg_error('08P01', 'no COPY TO in progress') }
	row, found := cursor.next()!
	if !found {
		session.copy_cursor = none
		return PgwireReply{}
	}
	mut cells := []PgwireCell{cap: cursor.columns.len}
	for column in cursor.columns {
		value := row.get(column.name.sub_entity_name)!
		oid := pg_wire_oid(column.typ)
		if !value.is_null && oid in [700, 701] {
			// Value.str() rounds for SQL display. Keep the original floating-point value in a dump.
			cells << PgwireCell{ value: value.f64_value().str() }
		} else {
			cells << pgwire_result_cell(value, oid)!
		}
	}
	return PgwireReply{ rows: [cells] }
}

fn (mut session PgwireSession) finish_copy(mut db vsql.Connection) !PgwireReply {
	session.copy_insert = none
	if session.copy_owns_transaction {
		db.query('COMMIT')!
		session.copy_owns_transaction = false
	}
	return PgwireReply{ transaction: db.pg_transaction_status().ascii_str() }
}

fn (mut session PgwireSession) abort_copy(mut db vsql.Connection) {
	if mut cursor := session.copy_cursor {
		cursor.close()
		session.copy_cursor = none
	}
	session.copy_insert = none
	if session.copy_owns_transaction {
		session.copy_owns_transaction = false
		if db.pg_transaction_status() != `I` {
			db.query('ROLLBACK') or {}
		}
	}
}
