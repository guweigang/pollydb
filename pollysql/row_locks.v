module pollysql

import sync
import time
import vsql

@[heap]
struct SqlRowLockBucket {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	locks                 map[string]u64
	waiters               map[u64]u64
	last_waiter_holder    map[u64]u64
	owner_keys            map[u64][]string
	owner_committed       map[u64]bool
	wait_queues           map[string][]u64
	owner_waiting_key     map[u64]string
	handoff_owner         map[string]u64
	handoff_deadline_ns   map[string]i64
	global_commit_seq     u64
	evicted_commit_seq    u64
	lock_commit_seq       map[string]u64
	owner_wait_commit_seq map[u64]u64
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
const row_lock_handoff_window_ns = i64(40_000_000)

fn (bucket &SqlRowLockBucket) current_lock_commit_seq(lk string) u64 {
	return bucket.lock_commit_seq[lk] or { bucket.evicted_commit_seq }
}

fn (mut bucket SqlRowLockBucket) record_lock_commit(lk string) {
	bucket.global_commit_seq++
	if bucket.lock_commit_seq.len > 8192 {
		// Compact old idle entries without ever allowing sequence numbers to go backwards.
		bucket.evicted_commit_seq = bucket.global_commit_seq
		bucket.lock_commit_seq.clear()
	}
	bucket.lock_commit_seq[lk] = bucket.global_commit_seq
}

fn row_lock_wait_token(scope string, lk string, owner u64) string {
	return '${scope}|${lk}|${owner}'
}

fn (mut bucket SqlRowLockBucket) enqueue_waiter(lk string, owner u64) {
	if prev := bucket.owner_waiting_key[owner] {
		if prev == lk {
			return
		}
		bucket.remove_waiter(prev, owner)
	}
	mut q := bucket.wait_queues[lk] or { []u64{} }
	if owner !in q {
		q << owner
		bucket.wait_queues[lk] = q
	}
	bucket.owner_waiting_key[owner] = lk
}

fn (mut bucket SqlRowLockBucket) remove_waiter(lk string, owner u64) {
	if q := bucket.wait_queues[lk] {
		filtered := q.filter(it != owner)
		if filtered.len == 0 {
			bucket.wait_queues.delete(lk)
		} else {
			bucket.wait_queues[lk] = filtered
		}
	}
	if cur := bucket.owner_waiting_key[owner] {
		if cur == lk {
			bucket.owner_waiting_key.delete(owner)
		}
	}
	if ho := bucket.handoff_owner[lk] {
		if ho == owner {
			bucket.handoff_owner.delete(lk)
			bucket.handoff_deadline_ns.delete(lk)
		}
	}
}

fn (mut bucket SqlRowLockBucket) handoff_next(scope string, lk string, now_ns i64, mut released []string) {
	if q := bucket.wait_queues[lk] {
		if q.len > 0 {
			next_owner := q[0]
			bucket.handoff_owner[lk] = next_owner
			bucket.handoff_deadline_ns[lk] = now_ns + row_lock_handoff_window_ns
			token := row_lock_wait_token(scope, lk, next_owner)
			if token !in released {
				released << token
			}
			return
		}
	}
	bucket.handoff_owner.delete(lk)
	bucket.handoff_deadline_ns.delete(lk)
	full_key := '${scope}|${lk}'
	if full_key !in released {
		released << full_key
	}
}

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
	scope := backend.row_lock_scope()
	mut reg := sql_row_locks
	mut bucket := reg.bucket(scope)
	mut mu := bucket.mutex
	mu.@lock()
	defer { mu.unlock() }
	now_ns := time.now().unix_nano()
	// If this owner was waiting on a lock (or held a handoff ticket) when aborted/closed,
	// remove it from the FIFO queue and pass the handoff baton immediately.
	if waiting_lk := bucket.owner_waiting_key[owner] {
		was_handoff := (bucket.handoff_owner[waiting_lk] or { u64(0) }) == owner
		bucket.remove_waiter(waiting_lk, owner)
		if was_handoff && (bucket.locks[waiting_lk] or { u64(0) }) == 0 {
			bucket.handoff_next(scope, waiting_lk, now_ns, mut backend.released_lock_keys)
		}
	}
	if keys := bucket.owner_keys[owner] {
		for k in keys {
			if holder := bucket.locks[k] {
				if holder == owner {
					bucket.locks.delete(k)
					if committed {
						bucket.record_lock_commit(k)
					}
					bucket.handoff_next(scope, k, now_ns, mut backend.released_lock_keys)
				}
			}
		}
		bucket.owner_keys.delete(owner)
	}
	bucket.waiters.delete(owner)
	bucket.last_waiter_holder.delete(owner)
	bucket.owner_wait_commit_seq.delete(owner)
	if bucket.owner_committed.len > 4096 {
		bucket.owner_committed.clear()
	}
	bucket.owner_committed[owner] = committed
}

fn (mut backend PollyBackend) set_nonblocking_row_lock_wait(enabled bool, elapsed_ms i64) {
	backend.nonblocking_lock_wait = enabled
	backend.lock_wait_elapsed_ms = elapsed_ms
	if enabled {
		backend.last_yielded_lock_key = ''
	}
}

fn (mut backend PollyBackend) last_yielded_row_lock_key() string {
	return backend.last_yielded_lock_key
}

fn (mut backend PollyBackend) take_released_row_lock_keys() []string {
	if backend.released_lock_keys.len == 0 {
		return []string{}
	}
	released := backend.released_lock_keys.clone()
	backend.released_lock_keys.clear()
	return released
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
	scope := backend.row_lock_scope()
	mut reg := sql_row_locks
	mut bucket := reg.bucket(scope)
	mut lock_keys := []string{cap: keys.len}
	for k in keys {
		// Hex-encode raw primary-key bytes so lock tokens remain strictly valid
		// UTF-8/ASCII when serialized across the JSON pgwire bridge.
		lk := table_name + ':' + k.hex()
		if lk !in lock_keys {
			lock_keys << lk
		}
	}
	lock_keys.sort()

	mut newly_acquired := []string{}
	deadline := time.now().add(row_lock_wait_timeout)
	for lk in lock_keys {
		for {
			mut mu := bucket.mutex
			mu.@lock()
			holder := bucket.locks[lk] or { u64(0) }
			now_ns := time.now().unix_nano()
			// Check whether another waiter holds an active FIFO handoff ticket.
			mut handoff_blocked_by := u64(0)
			if holder == 0 && backend.nonblocking_lock_wait && clause.wait == .wait {
				if ho := bucket.handoff_owner[lk] {
					if ho != owner {
						deadline_ns := bucket.handoff_deadline_ns[lk] or { i64(0) }
						if now_ns < deadline_ns {
							handoff_blocked_by = ho
						} else {
							// Expired handoff ticket: clear it so progress is guaranteed.
							bucket.handoff_owner.delete(lk)
							bucket.handoff_deadline_ns.delete(lk)
						}
					}
				} else if q := bucket.wait_queues[lk] {
					if q.len > 0 && q[0] != owner {
						// Queue has waiting owners; hand off to head instead of allowing barging.
						handoff_blocked_by = q[0]
						bucket.handoff_owner[lk] = q[0]
						bucket.handoff_deadline_ns[lk] = now_ns + row_lock_handoff_window_ns
						token := row_lock_wait_token(scope, lk, q[0])
						if token !in backend.released_lock_keys {
							backend.released_lock_keys << token
						}
					}
				}
			}
			if (holder == 0 && handoff_blocked_by == 0) || holder == owner {
				// Before taking the lock after waiting, verify whether ANY prior
				// holder committed this row since we started waiting (even across
				// multiple commits or expired handoffs). Keep our handoff baton
				// while vsql refreshes the READ COMMITTED snapshot immediately.
				if holder == 0 && backend.nonblocking_lock_wait {
					if seen_seq := bucket.owner_wait_commit_seq[owner] {
						cur_seq := bucket.current_lock_commit_seq(lk)
						if cur_seq > seen_seq {
							rollback_partial_locks(mut bucket, owner, newly_acquired)
							bucket.owner_wait_commit_seq[owner] = cur_seq
							bucket.handoff_owner[lk] = owner
							bucket.handoff_deadline_ns[lk] = now_ns + row_lock_handoff_window_ns
							bucket.waiters.delete(owner)
							bucket.last_waiter_holder.delete(owner)
							mu.unlock()
							return .snapshot_stale
						}
					}
				}
				if holder == 0 {
					bucket.locks[lk] = owner
					bucket.owner_keys[owner] << lk
					newly_acquired << lk
				}
				bucket.remove_waiter(lk, owner)
				bucket.waiters.delete(owner)
				bucket.last_waiter_holder.delete(owner)
				bucket.owner_wait_commit_seq.delete(owner)
				mu.unlock()
				break
			}
			if handoff_blocked_by != 0 {
				if backend.lock_wait_elapsed_ms >= row_lock_wait_timeout_ms {
					rollback_partial_locks(mut bucket, owner, newly_acquired)
					bucket.remove_waiter(lk, owner)
					bucket.waiters.delete(owner)
					bucket.last_waiter_holder.delete(owner)
					bucket.owner_wait_commit_seq.delete(owner)
					mu.unlock()
					return error_with_code('lock wait timeout exceeded', vsql.sqlstate_to_int('55P03'))
				}
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				if owner !in bucket.owner_wait_commit_seq {
					bucket.owner_wait_commit_seq[owner] = bucket.current_lock_commit_seq(lk)
				}
				bucket.enqueue_waiter(lk, owner)
				bucket.waiters[owner] = handoff_blocked_by
				bucket.last_waiter_holder[owner] = handoff_blocked_by
				backend.last_yielded_lock_key = row_lock_wait_token(scope, lk, owner)
				mu.unlock()
				return error_with_code('row lock busy', vsql.row_lock_yield_code)
			}
			// Row is currently locked by another transaction.
			if clause.wait == .nowait {
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				bucket.remove_waiter(lk, owner)
				bucket.waiters.delete(owner)
				bucket.last_waiter_holder.delete(owner)
				bucket.owner_wait_commit_seq.delete(owner)
				mu.unlock()
				return error_with_code('could not obtain lock on row in relation "${table_name}"',
					vsql.sqlstate_to_int('55P03'))
			}
			if clause.wait == .skip_locked {
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				bucket.remove_waiter(lk, owner)
				bucket.waiters.delete(owner)
				bucket.last_waiter_holder.delete(owner)
				bucket.owner_wait_commit_seq.delete(owner)
				mu.unlock()
				return .skipped
			}
			if bucket.would_deadlock(owner, holder) {
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				bucket.remove_waiter(lk, owner)
				bucket.waiters.delete(owner)
				bucket.last_waiter_holder.delete(owner)
				bucket.owner_wait_commit_seq.delete(owner)
				mu.unlock()
				return error_with_code('deadlock detected', vsql.sqlstate_to_int('40P01'))
			}
			if backend.nonblocking_lock_wait {
				if backend.lock_wait_elapsed_ms >= row_lock_wait_timeout_ms {
					rollback_partial_locks(mut bucket, owner, newly_acquired)
					bucket.remove_waiter(lk, owner)
					bucket.waiters.delete(owner)
					bucket.last_waiter_holder.delete(owner)
					bucket.owner_wait_commit_seq.delete(owner)
					mu.unlock()
					return error_with_code('lock wait timeout exceeded', vsql.sqlstate_to_int('55P03'))
				}
				rollback_partial_locks(mut bucket, owner, newly_acquired)
				if owner !in bucket.owner_wait_commit_seq {
					bucket.owner_wait_commit_seq[owner] = bucket.current_lock_commit_seq(lk)
				}
				bucket.enqueue_waiter(lk, owner)
				bucket.waiters[owner] = holder
				bucket.last_waiter_holder[owner] = holder
				backend.last_yielded_lock_key = row_lock_wait_token(scope, lk, owner)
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
