module pollysql

import os
import storage
import time
import vsql

fn test_isolation_level_syntax_and_show() ! {
	mut database := storage.MemoryDatabase.new('main')!
	mut conn := open_memory(mut database, 'main')!
	defer {
		conn.close()
	}
	conn.query('CREATE TABLE items (id INTEGER PRIMARY KEY, qty INTEGER)')!
	conn.query('INSERT INTO items VALUES (1, 10)')!

	conn.query('BEGIN TRANSACTION ISOLATION LEVEL SERIALIZABLE')!
	mut rows := conn.query('SHOW transaction_isolation')!
	assert (rows.next() or { panic('missing isolation row') }).get_string('TRANSACTION_ISOLATION')! == 'serializable'
	rows = conn.query('SHOW transaction_read_only')!
	assert (rows.next() or { panic('missing read_only row') }).get_string('TRANSACTION_READ_ONLY')! == 'off'
	conn.query('ROLLBACK')!

	conn.query('BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY')!
	rows = conn.query('SHOW transaction_isolation')!
	assert (rows.next() or { panic('missing isolation row') }).get_string('TRANSACTION_ISOLATION')! == 'repeatable read'
	rows = conn.query('SHOW transaction_read_only')!
	assert (rows.next() or { panic('missing read_only row') }).get_string('TRANSACTION_READ_ONLY')! == 'on'
	conn.query('ROLLBACK')!

	// SET TRANSACTION before first query succeeds; after first query returns 25001.
	conn.query('BEGIN')!
	conn.query('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE')!
	rows = conn.query('SHOW transaction_isolation')!
	assert (rows.next() or { panic('missing isolation row') }).get_string('TRANSACTION_ISOLATION')! == 'serializable'
	_ = conn.query('SELECT qty FROM items WHERE id = 1')!
	mut rejected := false
	conn.query('SET TRANSACTION ISOLATION LEVEL REPEATABLE READ') or {
		assert err.code() == vsql.sqlstate_to_int('25001'), err.msg()
		rejected = true
		vsql.Result{}
	}
	assert rejected
	conn.query('ROLLBACK')!
}

fn test_serializable_write_skew_returns_40001() ! {
	mut database := storage.MemoryDatabase.new('main')!
	mut t1 := open_memory(mut database, 'main')!
	defer { t1.close() }
	mut t2 := open_memory(mut database, 'main')!
	defer { t2.close() }

	t1.query('CREATE TABLE oncall (id INTEGER PRIMARY KEY, active INTEGER)')!
	t1.query('INSERT INTO oncall VALUES (1, 1), (2, 1)')!

	t1.query('BEGIN TRANSACTION ISOLATION LEVEL SERIALIZABLE')!
	t2.query('BEGIN')!
	t2.query('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE')!

	_ = t1.query('SELECT id FROM oncall WHERE active = 1')!
	_ = t2.query('SELECT id FROM oncall WHERE active = 1')!

	t1.query('UPDATE oncall SET active = 0 WHERE id = 1')!
	t2.query('UPDATE oncall SET active = 0 WHERE id = 2')!

	t1.query('COMMIT')!
	mut conflict := false
	t2.query('COMMIT') or {
		assert err.code() == vsql.sqlstate_to_int('40001'), err.msg()
		conflict = true
		vsql.Result{}
	}
	assert conflict
	t2.query('ROLLBACK')!
}

fn test_select_for_update_nowait_and_skip_locked() ! {
	mut database := storage.MemoryDatabase.new('main')!
	mut t1 := open_memory(mut database, 'main')!
	defer { t1.close() }
	mut t2 := open_memory(mut database, 'main')!
	defer { t2.close() }

	t1.query('CREATE TABLE jobs (id INTEGER PRIMARY KEY, status VARCHAR(16))')!
	t1.query("INSERT INTO jobs VALUES (1, 'open'), (2, 'open')")!

	t1.query('BEGIN')!
	mut r1 := t1.query('SELECT id FROM jobs WHERE id = 1 FOR UPDATE')!
	assert (r1.next() or { panic('missing job 1') }).get_int('ID')! == 1

	t2.query('BEGIN')!
	mut locked_err := false
	t2.query('SELECT id FROM jobs WHERE id = 1 FOR UPDATE NOWAIT') or {
		assert err.code() == vsql.sqlstate_to_int('55P03'), err.msg()
		locked_err = true
		vsql.Result{}
	}
	assert locked_err
	t2.query('ROLLBACK')!

	t2.query('BEGIN')!
	mut r2 := t2.query('SELECT id FROM jobs ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED')!
	assert (r2.next() or { panic('missing unlocked job') }).get_int('ID')! == 2
	assert r2.next() == none
	t2.query('ROLLBACK')!
	t1.query('ROLLBACK')!
}

fn test_select_for_update_concurrent_invite_code_read_committed_and_serializable() ! {
	root := os.join_path(os.temp_dir(), 'polly-for-update-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut init_conn := create_database(root, CreateOptions{ engine: .pollytree })!
	init_conn.query('CREATE TABLE invites (code VARCHAR(32) PRIMARY KEY, max_uses INTEGER, used_count INTEGER)')!
	init_conn.query("INSERT INTO invites VALUES ('INV1', 2, 0), ('INV2', 2, 0)")!
	init_conn.close()

	// 1) READ COMMITTED: concurrent T2 waits for T1, refreshes snapshot, sees used_count=1 and commits 2.
	mut t1 := open(root, 'main', 'main')!
	defer { t1.close() }
	mut t2 := open(root, 'main', 'main')!
	defer { t2.close() }

	t1.query('BEGIN')!
	mut row1 := t1.query("SELECT used_count FROM invites WHERE code = 'INV1' FOR UPDATE")!
	assert (row1.next() or { panic('missing INV1') }).get_int('USED_COUNT')! == 0

	t2.query('BEGIN')!
	worker := spawn fn (mut conn vsql.Connection) !(int, string) {
		mut r := conn.query("SELECT used_count FROM invites WHERE code = 'INV1' FOR UPDATE")!
		seen := int((r.next() or { return error('missing INV1 in t2') }).get_int('USED_COUNT')!)
		conn.query("UPDATE invites SET used_count = used_count + 1 WHERE code = 'INV1'")!
		conn.query('COMMIT')!
		return seen, ''
	}(mut t2)

	time.sleep(30 * time.millisecond)
	t1.query("UPDATE invites SET used_count = used_count + 1 WHERE code = 'INV1'")!
	t1.query('COMMIT')!

	seen_by_t2, _ := worker.wait()!
	assert seen_by_t2 == 1

	mut check := t1.query("SELECT used_count FROM invites WHERE code = 'INV1'")!
	assert (check.next() or { panic('missing final INV1') }).get_int('USED_COUNT')! == 2

	// 2) SERIALIZABLE: concurrent T2 waiting on FOR UPDATE must fail with 40001 after T1 commits.
	t1.query('BEGIN TRANSACTION ISOLATION LEVEL SERIALIZABLE')!
	_ = t1.query("SELECT used_count FROM invites WHERE code = 'INV2' FOR UPDATE")!
	t2.query('BEGIN TRANSACTION ISOLATION LEVEL SERIALIZABLE')!

	worker2 := spawn fn (mut conn vsql.Connection) int {
		_ = conn.query("SELECT used_count FROM invites WHERE code = 'INV2' FOR UPDATE") or {
			conn.query('ROLLBACK') or {}
			return err.code()
		}
		conn.query('ROLLBACK') or {}
		return 0
	}(mut t2)

	time.sleep(30 * time.millisecond)
	t1.query("UPDATE invites SET used_count = used_count + 1 WHERE code = 'INV2'")!
	t1.query('COMMIT')!

	err_code := worker2.wait()
	assert err_code == vsql.sqlstate_to_int('40001')
}

fn test_nonblocking_row_lock_detects_commit_across_expired_handoff() ! {
	mut bucket := &SqlRowLockBucket{}
	scope := 'test-handoff-seq'
	lk := 'docs:' + 'doc_0000'.bytes().hex()
	mut backend_a := PollyBackend{
		root_dir:              scope
		branch:                'main'
		lock_owner_id:         101
		nonblocking_lock_wait: true
	}
	mut backend_b := PollyBackend{
		root_dir:              scope
		branch:                'main'
		lock_owner_id:         102
		nonblocking_lock_wait: true
	}
	mut backend_c := PollyBackend{
		root_dir:              scope
		branch:                'main'
		lock_owner_id:         103
		nonblocking_lock_wait: true
	}
	// Put our dedicated bucket into registry for this isolated scope.
	mut reg := sql_row_locks
	mut rmu := reg.mutex
	rmu.@lock()
	reg.buckets['dir:' + scope + ':main'] = bucket
	rmu.unlock()
	defer {
		rmu.@lock()
		reg.buckets.delete('dir:' + scope + ':main')
		rmu.unlock()
	}

	// A acquires lock, B enqueues behind A.
	assert backend_a.acquire_row_locks('docs', ['doc_0000'.bytes()], vsql.RowLockClause{
		mode: .update
		wait: .wait
	})! == .acquired
	mut b_yielded := false
	backend_b.acquire_row_locks('docs', ['doc_0000'.bytes()], vsql.RowLockClause{
		mode: .update
		wait: .wait
	}) or {
		assert err.code() == vsql.row_lock_yield_code
		b_yielded = true
	}
	assert b_yielded

	// A commits and passes handoff baton to B.
	backend_a.release_row_locks(true)

	// C arrives while B holds the active handoff baton -> C yields behind B.
	mut c_yielded := false
	backend_c.acquire_row_locks('docs', ['doc_0000'.bytes()], vsql.RowLockClause{
		mode: .update
		wait: .wait
	}) or {
		assert err.code() == vsql.row_lock_yield_code
		c_yielded = true
	}
	assert c_yielded

	// Simulate B's handoff window expiring, then A committing again (or B never committing).
	// Even if C had recorded B as handoff_blocked_by, any commit since C started waiting
	// must trigger .snapshot_stale before C acquires the lock.
	bucket.handoff_deadline_ns[lk] = 0
	bucket.record_lock_commit(lk)
	outcome := backend_c.acquire_row_locks('docs', ['doc_0000'.bytes()], vsql.RowLockClause{
		mode: .update
		wait: .wait
	})!
	assert outcome == .snapshot_stale
	// Immediately after refreshing snapshot, C re-attempts and acquires cleanly.
	assert backend_c.acquire_row_locks('docs', ['doc_0000'.bytes()], vsql.RowLockClause{
		mode: .update
		wait: .wait
	})! == .acquired
	backend_c.release_row_locks(true)

	// Binary non-UTF-8 keys must still produce strictly ASCII-safe lock tokens for JSON bridge.
	raw_bin_key := [u8(0x80), 0xff, 0x00, 0xfe]
	assert backend_a.acquire_row_locks('bin_tbl', [raw_bin_key], vsql.RowLockClause{
		mode: .update
		wait: .wait
	})! == .acquired
	backend_b.acquire_row_locks('bin_tbl', [raw_bin_key], vsql.RowLockClause{
		mode: .update
		wait: .wait
	}) or {}
	wait_tok := backend_b.last_yielded_row_lock_key()
	assert wait_tok.contains('80ff00fe')
	for ch in wait_tok.bytes() {
		assert ch >= 0x20 && ch < 0x7f
	}
	backend_a.release_row_locks(true)
	released := backend_a.take_released_row_lock_keys()
	assert released.len > 0
	for tok in released {
		for ch in tok.bytes() {
			assert ch >= 0x20 && ch < 0x7f
		}
	}
}
