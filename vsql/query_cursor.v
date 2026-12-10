module vsql

// QueryCursor returns rows individually and reports execution errors from next.
// Exhaust it or call close before executing another statement on its connection.
@[heap]
pub struct QueryCursor {
pub:
	columns []Column
mut:
	pipeline      ?&RowScanPipeline
	buffered      Result
	connection    ?&Connection
	catalog       ?&CatalogConnection
	owns_snapshot bool
	closed        bool
}

fn (conn Connection) require_idle_cursor() ! {
	if conn.active_cursor != none {
		return error_with_code('55000: close the active SQL query cursor before executing another statement',
			sqlstate_to_int('55000'))
	}
}

pub fn (mut cursor QueryCursor) next() !(Row, bool) {
	if cursor.closed {
		return Row{}, false
	}
	if mut pipeline := cursor.pipeline {
		row, found := pipeline.next() or {
			if mut conn := cursor.connection {
				conn.transaction_aborted()
			}
			cursor.close()
			return err
		}
		if !found || pipeline.remaining == 0 {
			cursor.close()
		}
		return row, found
	}
	if row := cursor.buffered.next() {
		return row, true
	}
	cursor.close()
	return Row{}, false
}

pub fn (mut cursor QueryCursor) close() {
	if cursor.closed {
		return
	}
	cursor.closed = true
	cursor.pipeline = none
	cursor.buffered = Result{}
	if mut conn := cursor.connection {
		if cursor.owns_snapshot {
			if mut catalog := cursor.catalog {
				if mut backend := catalog.backend {
					backend.rollback()
				}
			}
		}
		conn.active_cursor = none
	}
	cursor.connection = none
	cursor.catalog = none
}

fn buffered_query_cursor(result Result) &QueryCursor {
	return &QueryCursor{ columns: result.columns, buffered: result }
}

pub fn (mut conn Connection) query_cursor(statement string) !&QueryCursor {
	conn.require_idle_cursor()!
	catalog := conn.catalog()
	if catalog.backend == none && catalog.storage.transaction_state == .aborted {
		return sqlstate_25p02()
	}
	mut prepared := conn.prepare(statement) or {
		conn.transaction_aborted()
		return err
	}
	return prepared.query_cursor(map[string]Value{})
}

pub fn (mut p PreparedStmt) query_cursor(params map[string]Value) !&QueryCursor {
	p.c.require_idle_cursor()!
	return p.open_query_cursor(params) or {
		p.c.transaction_aborted()
		return err
	}
}

fn (mut p PreparedStmt) open_query_cursor(params map[string]Value) !&QueryCursor {
	mut catalog := p.c.catalog()
	stmt := p.stmt
	if stmt is QueryExpression && !p.explain {
		p.c.authorize_access(SqlAccess{ operation: 'query' })!
		if mut backend := catalog.backend {
			if catalog.backend_state == .aborted {
				return sqlstate_25p02()
			}
			owns_snapshot := catalog.backend_state == .not_active
			if owns_snapshot {
				backend.begin_read()!
			}
			mut handed_off := false
			defer {
				if !handed_off && owns_snapshot {
					backend.rollback()
				}
			}
			t := start_timer()
			mut plan := create_query_expression_plan(stmt, p.combined_params(params), mut p.c,
				Correlation{})!
			if source := plan.backend_source() {
				pipeline := plan.compile_backend_scan(source)!
				if pipeline.consumed == plan.operations.len {
					cursor := &QueryCursor{
						columns:       plan.columns()
						pipeline:      pipeline
						connection:    p.c
						catalog:       catalog
						owns_snapshot: owns_snapshot
					}
					p.c.active_cursor = cursor
					handed_off = true
					return cursor
				}
			}
			rows := plan.execute([]Row{})!
			return buffered_query_cursor(new_result(plan.columns(), rows, p.elapsed_parse, t.elapsed()))
		}
	}
	return buffered_query_cursor(p.query(params)!)
}

// query_script_each executes each statement and closes its cursor after the
// visitor returns. A visitor can stop reading early or return an error.
pub fn (mut conn Connection) query_script_each(script string, visitor fn (mut QueryCursor) !) !int {
	conn.require_idle_cursor()!
	statements := conn.script_statements(script)!
	for tokens in statements {
		mut prepared := conn.prepare_tokens(tokens, script, conn.pg_identifiers) or {
			conn.transaction_aborted()
			return err
		}
		mut cursor := prepared.query_cursor(map[string]Value{})!
		visitor(mut cursor) or {
			cursor.close()
			return err
		}
		cursor.close()
	}
	return statements.len
}
