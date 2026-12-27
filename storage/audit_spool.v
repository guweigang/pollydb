module storage

// AuditSpool holds events until their stable IDs have been committed to Meta.
pub struct AuditSpool {
mut:
	db SqliteDatabase
}

pub struct AuditSpoolRow {
pub:
	sequence i64
	payload  string
}

pub fn AuditSpool.open(path string, create bool) !AuditSpool {
	mut db := open_sqlite_database(path, create)!
	configure_audit_spool(mut db, create) or {
		db.close() or {}
		return err
	}
	return AuditSpool{ db: db }
}

fn configure_audit_spool(mut db SqliteDatabase, create bool) ! {
	db.exec_none('PRAGMA synchronous = FULL')!
	if create {
		db.exec_none('PRAGMA journal_mode = WAL')!
		db.exec_none('CREATE TABLE IF NOT EXISTS pending (
			seq INTEGER PRIMARY KEY AUTOINCREMENT, payload TEXT NOT NULL
		)')!
	}
}

pub fn (mut spool AuditSpool) close() {
	spool.db.close() or {}
}

pub fn (spool &AuditSpool) append(payloads []string) ! {
	spool.db.exec_none('BEGIN IMMEDIATE')!
	spool.insert_pending(payloads) or {
		spool.db.exec_none('ROLLBACK') or {}
		return err
	}
}

fn (spool &AuditSpool) insert_pending(payloads []string) ! {
	stmt := spool.db.prepare('INSERT INTO pending (payload) VALUES (?1)')!
	defer { C.sqlite3_finalize(stmt) }
	for payload in payloads {
		spool.db.bind_text(stmt, 1, payload)!
		spool.db.step_done(stmt)!
		sqlite_stmt_reset(stmt)
	}
	spool.db.exec_none('COMMIT')!
}

pub fn (spool &AuditSpool) watermark() !i64 {
	stmt := spool.db.prepare('SELECT COALESCE(max(seq), 0) FROM pending')!
	defer { C.sqlite3_finalize(stmt) }
	if !spool.db.file_step_row(stmt)! {
		return error('audit spool watermark is missing')
	}
	return C.sqlite3_column_int64(stmt, 0)
}

// Use the sequence index without reading the event payloads.
pub fn (spool &AuditSpool) pending_batch(limit int) !(i64, bool) {
	stmt := spool.db.prepare('SELECT
		COALESCE((SELECT seq FROM pending ORDER BY seq LIMIT 1), 0),
		EXISTS(SELECT seq FROM pending ORDER BY seq LIMIT 1 OFFSET ?1)')!
	defer { C.sqlite3_finalize(stmt) }
	spool.db.bind_i64(stmt, 1, i64(limit - 1))!
	if !spool.db.file_step_row(stmt)! {
		return error('audit spool batch status is missing')
	}
	return C.sqlite3_column_int64(stmt, 0), C.sqlite3_column_int64(stmt, 1) != 0
}

pub fn (spool &AuditSpool) batch(watermark i64, limit int) ![]AuditSpoolRow {
	stmt := spool.db.prepare('SELECT seq, payload FROM pending WHERE seq <= ?1 ORDER BY seq LIMIT ?2')!
	defer { C.sqlite3_finalize(stmt) }
	spool.db.bind_i64(stmt, 1, watermark)!
	spool.db.bind_i64(stmt, 2, i64(limit))!
	mut rows := []AuditSpoolRow{}
	for spool.db.file_step_row(stmt)! {
		rows << AuditSpoolRow{C.sqlite3_column_int64(stmt, 0), sqlite_stmt_text(stmt, 1)}
	}
	return rows
}

pub fn (spool &AuditSpool) acknowledge(sequence i64) ! {
	stmt := spool.db.prepare('DELETE FROM pending WHERE seq <= ?1')!
	defer { C.sqlite3_finalize(stmt) }
	spool.db.bind_i64(stmt, 1, sequence)!
	spool.db.step_done(stmt)!
}
