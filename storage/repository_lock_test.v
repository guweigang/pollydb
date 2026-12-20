module storage

import os
import rand
import time

fn read_repository_while_locked(root string, ready chan bool, done chan bool) {
	ready <- true
	mut db := PersistentDatabase.open_published(root, 'main') or {
		done <- false
		return
	}
	db.close_without_checkpoint()
	done <- true
}

fn read_cached_repository(root string, done chan bool) {
	mut db := PersistentDatabase.open_catalog_snapshot(root, 'main') or {
		done <- false
		return
	}
	db.close_without_checkpoint()
	done <- true
}

fn test_published_catalog_hit_does_not_wait_for_repository_io() ! {
	root := os.join_path(os.vtmp_dir(), 'polly-catalog-hit-${rand.uuid_v4()}')
	defer { os.rmdir_all(root) or {} }
	mut db := init_database(root, 'main')!
	db.close_without_checkpoint()
	mut first := PersistentDatabase.open_catalog_snapshot(root, 'main')!
	defer { first.close_without_checkpoint() }
	mut second := PersistentDatabase.open_catalog_snapshot(root, 'main')!
	assert first.published_catalog == second.published_catalog
	second.close_without_checkpoint()
	mut guard := acquire_repository_io(root)!
	done := chan bool{cap: 1}
	reader := spawn read_cached_repository(root, done)
	mut completed := false
	select {
		ok := <-done { completed = ok }
		2 * time.second {}
	}
	guard.release()
	reader.wait()
	assert completed
}

fn test_repository_io_isolates_other_repositories_and_serializes_aliases() ! {
	scratch := os.join_path(os.vtmp_dir(), 'polly-repository-lock-${rand.uuid_v4()}')
	defer { os.rmdir_all(scratch) or {} }
	meta := os.join_path(scratch, 'meta')
	user := os.join_path(scratch, 'user')
	for root in [meta, user] {
		mut db := init_database(root, 'main')!
		db.close_without_checkpoint()
	}
	mut alias := os.join_path(meta, '..', 'meta')
	$if !windows {
		alias = os.join_path(scratch, 'alias')
		os.symlink(meta, alias)!
	}

	mut meta_guard := acquire_repository_io(meta)!
	ready := chan bool{cap: 2}
	independent := chan bool{cap: 1}
	same_repo := chan bool{cap: 1}
	other_thread := spawn read_repository_while_locked(user, ready, independent)
	alias_thread := spawn read_repository_while_locked(alias, ready, same_repo)
	_ := <-ready
	_ := <-ready
	mut opened := false
	select {
		ok := <-independent {
			opened = ok
		}
		2 * time.second {
		}
	}
	select {
		_ := <-same_repo {
			meta_guard.release()
			alias_thread.wait()
			other_thread.wait()
			assert false, 'an alias of the locked repository opened before release'
			return
		}
		50 * time.millisecond {
		}
	}
	meta_guard.release()
	other_thread.wait()
	alias_thread.wait()
	assert opened, 'an unrelated repository was blocked by the Meta lock'
	assert <-same_repo
	// A backup that sees both names should acquire this repository once.
	with_backup_sources([meta, alias], [], fn () ! {})!
}

fn resolve_repository_lock_repeatedly(root string, start chan bool) string {
	_ := <-start
	for _ in 0 .. 500 {
		_ = repository_lock_path(root, 'repository.lock') or { return err.msg() }
	}
	return ''
}

fn acquire_repository_io_repeatedly(root string, start chan bool) string {
	_ := <-start
	for _ in 0 .. 500 {
		mut guard := acquire_repository_io(root) or { return err.msg() }
		guard.release()
	}
	return ''
}

fn test_repository_lock_resolution_does_not_block_windows_writers() ! {
	$if windows {
		root := os.join_path(os.vtmp_dir(), 'polly-lock-race-${rand.uuid_v4()}')
		defer { os.rmdir_all(root) or {} }
		mut initial := acquire_repository_io(root)!
		initial.release()
		start := chan bool{cap: 4}
		mut workers := []thread string{}
		for _ in 0 .. 2 {
			workers << spawn resolve_repository_lock_repeatedly(root, start)
			workers << spawn acquire_repository_io_repeatedly(root, start)
		}
		for _ in 0 .. workers.len {
			start <- true
		}
		results := workers.wait()
		assert results.all(it == ''), results.str()
	}
}
