module pollymeta

import json2
import os
import pollyhub
import rand
import storage
import time

const audit_batch_size = 128
const audit_poll_interval = 100 * time.millisecond
// Only coalesce already durable events. Keep foreground queue capacity
// and acknowledgement latency independent of the Meta write batch.
const audit_publish_limit = 512
const audit_batch_wait = 4 * time.second

struct QueuedAudit {
	id    string
	event pollyhub.SecurityAudit
}

struct AuditRequest {
	entries []string
	done    chan string
}

struct AuditWorker {
	requests chan AuditRequest
	stop     chan bool
	writer   thread
	drainer  thread
}

fn (registry Registry) audit_spool_path() string {
	return os.join_path(registry.root, '.audit-spool', 'pending.sqlite')
}

pub fn (mut registry Registry) start_audit() ! {
	os.mkdir_all(registry.root)!
	path := registry.audit_spool_path()
	dir := os.dir(path)
	if os.is_link(dir) || os.is_link(path) {
		return error('audit spool must be in a local directory')
	}
	if !os.is_dir(dir) {
		os.mkdir(dir, mode: 0o700) or {
			if !os.is_dir(dir) {
				return err
			}
		}
	}
	mut spool := storage.AuditSpool.open(path, true)!
	$if !windows {
		os.chmod(path, 0o600) or {
			spool.close()
			return err
		}
	}
	// Recover accepted events before serving traffic on this daemon.
	registry.flush_audit() or {
		spool.close()
		return err
	}
	mut pending := storage.AuditSpool.open(path, false) or {
		spool.close()
		return err
	}
	requests := chan AuditRequest{cap: audit_batch_size}
	stop := chan bool{cap: 1}
	writer := spawn write_audit_requests(spool, requests)
	drainer := spawn drain_audit_requests(registry, pending, stop)
	registry.audit_worker = AuditWorker{requests, stop, writer, drainer}
}

pub fn (mut registry Registry) stop_audit() {
	if worker := registry.audit_worker {
		worker.requests.close()
		worker.writer.wait()
		worker.stop <- true
		worker.drainer.wait()
		registry.audit_worker = none
		registry.flush_audit() or {
			eprintln('pollyd: audit shutdown flush failed: ${err}')
		}
	}
}

fn write_audit_requests(opened storage.AuditSpool, requests chan AuditRequest) {
	mut spool := opened
	defer { spool.close() }
	for {
		first := <-requests or { break }
		mut batch := [first]
		mut entries := first.entries.clone()
		for entries.len < audit_batch_size {
			select {
				next := <-requests {
					batch << next
					entries << next.entries
				}
				else {
					break
				}
			}
		}
		mut write_error := ''
		spool.append(entries) or { write_error = err.msg() }
		for req in batch {
			req.done <- write_error
		}
	}
}

fn drain_audit_requests(registry Registry, pending storage.AuditSpool, stop chan bool) {
	mut spool := pending
	defer { spool.close() }
	mut oldest := i64(0)
	mut first_seen := i64(0)
	for {
		select {
			_ := <-stop {
				return
			}
			audit_poll_interval {
				sequence, full := spool.pending_batch(audit_publish_limit) or {
					eprintln('pollyd: pending audit check failed: ${err}')
					continue
				}
				now := time.sys_mono_now()
				if sequence != oldest {
					oldest = sequence
					first_seen = now
				}
				// The SQLite spool already holds every acknowledged event durably.
				// Amortize Meta commits while keeping a bound for sparse traffic.
				if sequence == 0 || (!full && now - first_seen < audit_batch_wait) {
					continue
				}
				registry.drain_audit_batch(spool, false) or {
					eprintln('pollyd: pending audit flush failed: ${err}')
				}
			}
		}
	}
}

pub fn (registry Registry) audit_security(event pollyhub.SecurityAudit) ! {
	registry.audit_security_batch([event])!
}

// Acknowledgment covers the durable SQLite transaction for the full group.
pub fn (registry Registry) audit_security_batch(events []pollyhub.SecurityAudit) ! {
	if events.len == 0 {
		return
	}
	// Keep new rows close in key order so a batch edits adjacent leaves.
	// Existing UUIDs and replayed spool entries retain their original keys.
	entries := events.map(QueuedAudit{rand.uuid_v7(), it})
	if worker := registry.audit_worker {
		done := chan string{cap: 1}
		payloads := entries.map(json2.encode(it))
		sent := select {
			worker.requests <- AuditRequest{payloads, done} {
			}
		}
		if !sent {
			return error('audit writer has stopped')
		}
		failure := <-done
		if failure != '' {
			return error(failure)
		}
		return
	}
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	registry.commit_audit_locked(entries)!
}

pub fn (registry Registry) flush_audit() ! {
	registry.drain_audit(true)!
}

fn (registry Registry) drain_audit(all bool) ! {
	path := registry.audit_spool_path()
	if !os.exists(path) {
		return
	}
	mut spool := storage.AuditSpool.open(path, false)!
	defer { spool.close() }
	registry.drain_audit_batch(spool, all)!
}

fn (registry Registry) drain_audit_batch(spool &storage.AuditSpool, all bool) ! {
	if spool.watermark()! == 0 {
		return
	}
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	registry.flush_audit_spool_locked(spool, all)!
}

// The Registry lock serializes consumers. Appends can continue while Meta
// commits; each drain copies only events accepted by its initial watermark.
fn (registry Registry) flush_audit_spool_locked(spool &storage.AuditSpool, all bool) ! {
	watermark := spool.watermark()!
	for {
		batch := spool.batch(watermark, audit_publish_limit)!
		if batch.len == 0 {
			return
		}
		mut entries := []QueuedAudit{cap: batch.len}
		for row in batch {
			entries << json2.decode[QueuedAudit](row.payload)!
		}
		registry.commit_audit_locked(entries)!
		spool.acknowledge(batch.last().sequence)!
		if !all {
			return
		}
	}
}

fn (registry Registry) flush_audit_locked() ! {
	path := registry.audit_spool_path()
	if !os.exists(path) {
		return
	}
	mut spool := storage.AuditSpool.open(path, false)!
	defer { spool.close() }
	registry.flush_audit_spool_locked(spool, true)!
}
