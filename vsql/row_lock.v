module vsql

pub enum RowLockMode {
	none
	update
	no_key_update
	share
	key_share
}

pub enum RowLockWait {
	wait
	nowait
	skip_locked
}

pub struct RowLockClause {
pub:
	mode RowLockMode
	wait RowLockWait
}

pub enum RowLockOutcome {
	acquired
	skipped
	snapshot_stale
}

interface RowLockingBackend {
mut:
	lock_rows(table Table, keys [][]u8, clause RowLockClause) !RowLockOutcome
	refresh_read_committed_snapshot() !bool
}

pub interface NonBlockingRowLockBackend {
mut:
	set_nonblocking_row_lock_wait(enabled bool, elapsed_ms i64)
	last_yielded_row_lock_key() string
	take_released_row_lock_keys() []string
}

const row_lock_retry_code = -40001
pub const row_lock_yield_code = -40002

fn row_lock_retry_error() IError {
	return error_with_code('row lock snapshot refresh required', row_lock_retry_code)
}

fn parse_row_lock_share(word string, key bool) !RowLockMode {
	if word.to_upper_ascii() != 'SHARE' {
		return sqlstate_42601('unexpected FOR locking mode: ${word}')
	}
	return if key { .key_share } else { .share }
}

fn parse_row_lock_wait(word string, skip bool) !RowLockWait {
	upper := word.to_upper_ascii()
	if skip {
		if upper != 'LOCKED' {
			return sqlstate_42601('expected LOCKED after SKIP')
		}
		return .skip_locked
	}
	if upper != 'NOWAIT' {
		return sqlstate_42601('unexpected locking option: ${word}')
	}
	return .nowait
}

struct RowLockOperation {
	table   Table
	clause  RowLockClause
	columns Columns
mut:
	conn &Connection
}

fn (o RowLockOperation) str() string {
	mode := match o.clause.mode {
		.update { 'FOR UPDATE' }
		.no_key_update { 'FOR NO KEY UPDATE' }
		.share { 'FOR SHARE' }
		.key_share { 'FOR KEY SHARE' }
		.none { '' }
	}
	wait := match o.clause.wait {
		.wait { '' }
		.nowait { ' NOWAIT' }
		.skip_locked { ' SKIP LOCKED' }
	}
	return 'LOCK ${o.table.name} (${mode}${wait})'
}

fn (o RowLockOperation) columns() Columns {
	return o.columns
}

fn (mut o RowLockOperation) execute(rows []Row) ![]Row {
	if rows.len == 0 || o.clause.mode == .none {
		return rows
	}
	mut catalog := o.conn.catalog()
	if mut backend := catalog.backend {
		if mut backend is RowLockingBackend {
			if o.clause.wait == .skip_locked {
				mut kept := []Row{cap: rows.len}
				for row in rows {
					if row.id.len == 0 {
						kept << row
						continue
					}
					outcome := backend.lock_rows(o.table, [row.id], o.clause)!
					if outcome == .acquired {
						kept << row
					}
				}
				return kept
			}
			mut keys := [][]u8{cap: rows.len}
			for row in rows {
				if row.id.len > 0 {
					keys << row.id
				}
			}
			if keys.len == 0 {
				return rows
			}
			outcome := backend.lock_rows(o.table, keys, o.clause)!
			if outcome == .snapshot_stale {
				return row_lock_retry_error()
			}
		}
	}
	return rows
}
