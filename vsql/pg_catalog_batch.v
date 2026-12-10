module vsql

pub fn pg_catalog_batch_statements(source string) ![]string {
	tokens := tokenize(source)!
	chars := source.trim(';').runes()
	mut statements := []string{}
	mut start := 0
	for token in tokens {
		if token.token == token_operator_semicolon {
			statement := chars[start..token.end - 1].string().trim_space()
			if statement != '' {
				statements << statement
			}
			start = token.end
		}
	}
	if start < chars.len {
		statement := chars[start..].string().trim_space()
		if statement != '' {
			statements << statement
		}
	}
	return statements
}

pub fn (prepared PreparedStmt) is_pg_catalog_batch_read() bool {
	return prepared.stmt is QueryExpression
}

pub fn (mut conn Connection) pg_restore_catalog_search_path(schema string) {
	conn.current_schema = schema
}

pub fn (conn &Connection) pg_report_catalog_read(success bool) ! {
	conn.report_access_result(SqlAccess{ operation: 'query' }, success)!
}

pub fn (conn &Connection) pg_authorize_catalog_read() ! {
	conn.authorize_access(SqlAccess{ operation: 'query' }) or {
		if conn.access_batch_result_handler == none {
			conn.pg_report_catalog_read(false)!
		}
		return err
	}
}

interface PgCatalogSnapshotBackend {
mut:
	begin_catalog_snapshot() !
}

// A catalog batch owns a snapshot internally. Its client statements still
// authorize and audit individually.
pub fn (mut conn Connection) pg_begin_catalog_snapshot() !bool {
	conn.require_idle_cursor()!
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		if mut backend is PgCatalogSnapshotBackend {
			if catalog.backend_state != .not_active {
				return sqlstate_25001()
			}
			conn.authorize_access(SqlAccess{ operation: 'query' })!
			backend.begin_catalog_snapshot()!
			catalog.backend_state = .active
			conn.pg_set_read_only(true)
			return true
		}
	}
	return false
}

pub fn (mut conn Connection) pg_end_catalog_snapshot() {
	conn.pg_release_backend_transaction()
}

interface PgImplicitTransactionBackend {
	pg_implicit_transaction_unchanged() bool
}

// Sync can release an unchanged implicit transaction without executing an
// internal COMMIT statement. The executed queries keep their own audit.
pub fn (mut conn Connection) pg_finish_unchanged_implicit_transaction() !bool {
	catalog := conn.catalog()
	if catalog.backend_state != .active || catalog.transaction_writes || conn.pending_access.len > 0 {
		return false
	}
	if backend := catalog.backend {
		if backend is PgImplicitTransactionBackend && backend.pg_implicit_transaction_unchanged() {
			conn.reauthorize_writes()!
			conn.pg_release_backend_transaction()
			return true
		}
	}
	return false
}

fn (mut conn Connection) pg_release_backend_transaction() {
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		backend.rollback()
		catalog.backend_state = .not_active
		catalog.savepoints.clear()
	}
	conn.pg_set_read_only(false)
	conn.pending_access.clear()
}
