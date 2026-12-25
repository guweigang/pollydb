module pollysql

import sync
import time
import vsql

@[heap]
struct SqlRowLockBucket {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	locks              map[string]u64
	waiters            map[u64]u64
	last_waiter_holder map[u64]u64
	owner_keys         map[u64][]string
	owner_committed    map[u64]bool
}

@[heap]
struct SqlRowLockRegistry {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	next_owner u64 = 1
	buckets    map[string]&SqlRowLockBucket
}

const sql_row_locks = &SqlRowLockRegistry{}

pub fn row_lock_bucket_count() int {
	mut reg := sql_row_locks
	mut mu := reg.mutex
	mu.@lock()
	defer { mu.unlock() }
	return reg.buckets.len
}

const row_lock_wait_timeout = 30 * time.second
const row_lock_wait_timeout_ms = i64(30_000)

fn (mut reg SqlRowLockRegistry) alloc_owner() u64 {
	mut mu := reg.mutex
	mu.@lock()
	defer { mu.unlock() }
	id := reg.next_owner
	reg.next_owner++
	return id
}

fn (mut reg SqlRowLockRegistry) bucket(scope string) &SqlRowLockBucket {
	mut mu := reg.mutex
	mu.@lock()
	defer { mu.unlock() }
	return reg.buckets[scope] or {
		b := &SqlRowLockBucket{}
		reg.buckets[scope] = b
		b
	}
}

fn (backend PollyBackend) row_lock_scope() string {
	if database := backend.local {
		return database.lock_scope_id() + ':' + backend.branch
	}
	return 'dir:' + backend.root_dir + ':' + backend.branch
}

fn (mut backend PollyBackend) ensure_lock_owner() u64 {
	if backend.lock_owner_id == 0 {
		mut reg := sql_row_locks
		backend.lock_owner_id = reg.alloc_owner()
	}
	return backend.lock_owner_id
}

fn (mut backend PollyBackend) release_row_locks(committed bool) {
	owner := backend.lock_owner_id
	if owner == 0 {
		return
	}
	backend.lock_owner_id = 0
	mut reg := sql_row_locks
	mut bucket := reg.bucket(backend.row_lock_scope())
	mut mu := bucket.mutex
	mu.@lock()
	defer { mu.unlock() }
	if keys := bucket.owner_keys[owner] {
		for k in keys {
			if holder := bucket.locks[k] {
				if holder == owner {
					bucket.locks.delete(k)
				}
			}
		}
		bucket.owner_keys.delete(owner)
	}
	bucket.waiters.delete(owner)
	bucket.last_waiter_holder.delete(owner)
	if bucket.owner_committed.len > 4096 {
		bucket.owner_committed.clear()
	}
	bucket.owner_committed[owner] = committed
}

fn (mut backend PollyBackend) set_nonblocking_row_lock_wait(enabled bool, elapsed_ms i64) {
	backend.nonblocking_lock_wait = enabled
	backend.lock_wait_elapsed_ms = elapsed_ms
}

fn (bucket &SqlRowLockBucket) would_deadlock(waiter u64, holder u64) bool {
	mut current := holder
	for _ in 0 .. 1024 {
		if current == waiter {
			return true
		}
		next := bucket.waiters[current] or { return false }
		current = next
	}
	return false
}

fn (mut backend PollyBackend) acquire_row_locks(table_name string, keys [][]u8, clause vsql.RowLockClause) !vsql.RowLockOutcome {
	if keys.len == 0 {
		return .acquired
	}
	owner := backend.ensure_lock_owner()
	mut reg := sql_row_locks
	mut bucket := reg.bucket(backend.row_lock_scope())
	mut lock_keys := []string{cap: keys.len}
	for k in keys {
		lk := table_name + '\x00' + k.bytestr()
		if lk !in lock_keys {
			lock_keys << lk
		}
	}
	lock_keys.sort()

	mut newly_acquired := []string{}
	deadline := time.now().add(row_lock_wait_timeout)
	if backend.nonblocking_lock_wait {
		mut mu := bucket.mutex
		mu.@lock()
		if prev_holder := bucket.last_waiter_holder[owner] {
			mut still_held_by_prev := false
			for lk in lock_keys {
				if (bucket.locks[lk] or { u64(0) }) == prev_holder {
					still_held_by_prev = true
					break
				}
			}
			if !still_held_by_prev {
				committed := bucket.owner_committed[prev_holder] or { false }
				bucket.last_waiter_holder.delete(owner)
				bucket.waiters.delete(owner)
				if committed {
					mu.unlock()
					return .snapshot_stale
				}
			}
		}
		mu.unlock()
	}
	for lk in lock_keys {
		for {
			mut mu := bucket.mutex
			mu.@lock()
			holder := bucket.locks[lk] or { u64(0) }
			if holder == 0 || holder == owner {
				if holder == 0 {
					bucket.locks[lk] = owner
					bucket.owner_keys[owner] << lk
					newly_acquired << lk
				}
				bucket.waiters.delete(owner)
				bucket.last_waiter_holder.delete(owner)
				mu.unlock()
				break
			}
			// Row is currently locked by another transaction.
			if clause.wait == .nowait {
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				bucket.waiters.delete(owner)
				bucket.last_waiter_holder.delete(owner)
				mu.unlock()
				return error_with_code('could not obtain lock on row in relation "${table_name}"',
					vsql.sqlstate_to_int('55P03'))
			}
			if clause.wait == .skip_locked {
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				bucket.waiters.delete(owner)
				bucket.last_waiter_holder.delete(owner)
				mu.unlock()
				return .skipped
			}
			if bucket.would_deadlock(owner, holder) {
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				bucket.waiters.delete(owner)
				bucket.last_waiter_holder.delete(owner)
				mu.unlock()
				return error_with_code('deadlock detected', vsql.sqlstate_to_int('40P01'))
			}
			if backend.nonblocking_lock_wait {
				if backend.lock_wait_elapsed_ms >= row_lock_wait_timeout_ms {
					rollback_partial_locks(mut bucket, owner, newly_acquired)
					bucket.waiters.delete(owner)
					bucket.last_waiter_holder.delete(owner)
					mu.unlock()
					return error_with_code('lock wait timeout exceeded', vsql.sqlstate_to_int('55P03'))
				}
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				bucket.waiters[owner] = holder
				bucket.last_waiter_holder[owner] = holder
				mu.unlock()
				return error_with_code('row lock busy', vsql.row_lock_yield_code)
			}
			if time.now() >= deadline {
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				bucket.waiters.delete(owner)
				mu.unlock()
				return error_with_code('lock wait timeout exceeded', vsql.sqlstate_to_int('55P03'))
			}
			bucket.waiters[owner] = holder
			mu.unlock()

			// Wait until holder releases this lock.
			for {
				time.sleep(2 * time.millisecond)
				mu.@lock()
				current_holder := bucket.locks[lk] or { u64(0) }
				if current_holder != holder {
					committed := bucket.owner_committed[holder] or { false }
					bucket.waiters.delete(owner)
					if committed {
						rollback_partial_locks(mut bucket, owner, newly_acquired)
						mu.unlock()
						return .snapshot_stale
					}
					mu.unlock()
					break
				}
				if time.now() >= deadline {
					rollback_partial_locks(mut bucket, owner, newly_acquired)
					bucket.waiters.delete(owner)
					mu.unlock()
					return error_with_code('lock wait timeout exceeded', vsql.sqlstate_to_int('55P03'))
				}
				mu.unlock()
			}
		}
	}
	return .acquired
}

fn rollback_partial_locks(mut bucket SqlRowLockBucket, owner u64, newly []string) {
	if newly.len == 0 {
		return
	}
	for lk in newly {
		if holder := bucket.locks[lk] {
			if holder == owner {
				bucket.locks.delete(lk)
			}
		}
	}
	if existing := bucket.owner_keys[owner] {
		bucket.owner_keys[owner] = existing.filter(it !in newly)
	}
}

fn (mut backend PollyBackend) lock_rows(table vsql.Table, keys [][]u8, clause vsql.RowLockClause) !vsql.RowLockOutcome {
	spec := backend.spec(table)!
	return backend.acquire_row_locks(spec.name(), keys, clause)
}

fn (mut backend PollyBackend) refresh_read_committed_snapshot() !bool {
	if !backend.active || backend.read_only || backend.branch_change != none
		|| backend.sequence_used || backend.savepoints.len > 0 || backend.tx.has_changes()
		|| backend.s3_repository != none {
		return false
	}
	if mut database := backend.local {
		backend.tx = database.begin(backend.branch)!
		return true
	}
	backend.db.close_without_checkpoint()
	backend.begin_repository_access(false)!
	return true
}
