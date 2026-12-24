module pollymeta

import json2
import os
import pollyhub
import storage
import time

fn test_accepted_audit_survives_restart_and_backup_drains_pending_events() ! {
	root := os.join_path(os.vtmp_dir(), 'polly-audit-replay-${os.getpid()}-${time.utc().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	registry := Registry{ root: root }
	_ = registry.read_security()!
	path := registry.audit_spool_path()
	os.mkdir_all(os.dir(path))!
	mut spool := storage.AuditSpool.open(path, true)!
	first := QueuedAudit{'already-committed', pollyhub.SecurityAudit{ timestamp: 1, operation: 'query' }}
	second := QueuedAudit{'pending-event', pollyhub.SecurityAudit{ timestamp: 2, operation: 'query' }}
	spool.append([json2.encode(first), json2.encode(second)])!
	spool.close()

	// Simulate a crash between the Meta commit and the queue acknowledgment.
	record_audit_fixture(registry, first)!
	registry.with_backup_registry(fn [registry, first, second] (_ []Database) ! {
		mut db := registry.open_store()!
		defer { db.close_without_checkpoint() }
		session := read_session(mut db)!
		rows := session.scan_table(mut db, audit_table, 0)!
		assert rows.len == 2
		assert rows.map(it.primary_key.bytestr()).sorted() == [first.id, second.id].sorted()
	})!
	mut recovered := storage.AuditSpool.open(path, false)!
	defer { recovered.close() }
	assert recovered.watermark()! == 0
}

fn record_audit_fixture(registry Registry, entry QueuedAudit) ! {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	registry.commit_audit_locked([entry])!
}

fn test_request_acknowledges_audit_without_opening_meta() ! {
	root := os.join_path(os.vtmp_dir(), 'polly-audit-ack-${os.getpid()}-${time.utc().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut registry := Registry{ root: root }
	_ = registry.read_security()!
	registry.start_audit()!
	defer { registry.stop_audit() }
	event := pollyhub.SecurityAudit{ timestamp: 73, operation: 'query' }
	next := pollyhub.SecurityAudit{ timestamp: 74, operation: 'query', allowed: true }
	{
		mut guard := registry.acquire()!
		defer { release(mut guard) }
		registry.audit_security_batch([event, next])!
		mut spool := storage.AuditSpool.open(registry.audit_spool_path(), false)!
		defer { spool.close() }
		rows := spool.batch(spool.watermark()!, 10)!
		assert rows.len == 2
		decoded := rows.map(json2.decode[QueuedAudit](it.payload)!)
		assert decoded.map(it.event) == [event, next]
		assert decoded[0].id != decoded[1].id
	}
	assert registry.security_audit('', 10)!.map(it.timestamp).sorted() == [i64(73), 74]
}

fn check_security_read(registry Registry, result chan bool) {
	roles := registry.catalog_roles() or {
		result <- false
		return
	}
	_ := registry.read_security() or {
		result <- false
		return
	}
	databases := registry.catalog_databases() or {
		result <- false
		return
	}
	result <- roles.any(it.name == system_user_name)
		&& databases.any(it.name == maintenance_database)
}

fn test_published_security_read_ignores_registry_writer_lock() ! {
	root := os.join_path(os.vtmp_dir(), 'polly-security-reader-${os.getpid()}-${time.utc().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	registry := Registry{root: root}
	_ := registry.read_security()!
	mut guard := registry.acquire()!
	result := chan bool{cap: 1}
	worker := spawn check_security_read(registry, result)
	mut completed := false
	select {
		ok := <-result { completed = ok }
		2 * time.second {}
	}
	release(mut guard)
	worker.wait()
	assert completed
}

fn test_audit_pins_current_permissions_and_moves_cache_to_audit_head() ! {
	root := os.join_path(os.vtmp_dir(), 'polly-audit-cache-${os.getpid()}-${time.utc().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	registry := Registry{ root: root, security_cache: &SecurityCache{} }
	old := registry.security_snapshot()!
	registry.update_security(fn (mut state pollyhub.SecurityState) ! {
		state.users['reader'] = pollyhub.User{
			id: '9d540c6a-7a18-460e-8fd2-6c513e3e71f8'
			name: 'reader'
			login: true
			sysadmin: true
			verifier: 'fixture-verifier'
		}
	})!
	{
		mut guard := registry.acquire()!
		defer { release(mut guard) }
		registry.pin_audit_security()!
		defer { registry.unpin_audit_security() }
		cache := registry.security_cache or { return error('missing security cache') }
		current, pinned := cache.get()
		assert pinned
		assert current.head != old.head
		assert current.state.active_user('reader')!.login
		// A pinned security read can proceed even if the repository lock file
		// is unavailable during an audit publication.
		lock_path := os.join_path(root, '.pollydb', 'repository.lock')
		os.rm(lock_path)!
		os.mkdir(lock_path)!
		defer { os.rmdir(lock_path) or {} }
		assert registry.read_security()!.active_user('reader')!.login
	}
	record_audit_fixture(registry, QueuedAudit{'cached-audit', pollyhub.SecurityAudit{
		timestamp: 75
		user: 'reader'
		operation: 'query'
		allowed: true
	}})!
	cache := registry.security_cache or { return error('missing security cache') }
	current, pinned := cache.get()
	repo := storage.Repository.open_published(storage.local_backend_paths(root).repository_meta)!
	assert !pinned
	assert current.head == repo.branch(registry_branch)!.commit_cid
	assert registry.security_audit('', 10)!.map(it.timestamp) == [i64(75)]
}
