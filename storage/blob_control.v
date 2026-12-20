module storage

import os
import sync
import time

// One scheduler per mounted prefix. Only short state transitions are locked.
// No S3 request, cache scan or migration batch runs under this mutex.
@[heap]
struct BlobControls {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	policy BlobPolicy
	active      map[string]bool
	retrying    map[string]bool
	gc_running  bool
	gc_result   string
	gc_finished i64
}

// All prefixes share the in-flight digest fence. Serialize scans only.
const collection_lock = sync.new_mutex()

fn (worker BlobWorker) request_path(root string) string {
	return os.join_path(repository_layout_dir(root), 'blob-jobs', worker.backend.id, 'requested')
}

fn (worker BlobWorker) gc_available() bool {
	return worker.jobs.exclusive && worker.backend.store.prefix != ''
}

fn (worker BlobWorker) reserve_collection() bool {
	mut controls := worker.controls
	mut mutex := controls.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if controls.gc_running { return false }
	controls.gc_running = true
	return true
}

fn (worker BlobWorker) run_collection(source string) {
	mut scan := collection_lock
	scan.@lock()
	defer { scan.unlock() }
	mut outcome := 'completed'
	worker.gc_pass(source) or {
		eprintln('blob-gc: ${err}')
		outcome = 'failed'
	}
	mut controls := worker.controls
	mut mutex := controls.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	controls.gc_running = false
	controls.gc_result = outcome
	controls.gc_finished = time.utc().unix()
}

fn (worker BlobWorker) migration_enabled(root string) bool {
	mut controls := worker.controls
	mut mutex := controls.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	return controls.active[root]
}

fn (worker BlobWorker) migration_state(root string, mut status BlobStatus) {
	mut controls := worker.controls
	mut mutex := controls.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	status.gc_running = controls.gc_running
	status.gc_finished = controls.gc_finished
	status.gc_result = controls.gc_result
	status.gc_available = worker.gc_available()
	status.migration_active = controls.active[root]
	status.migration_retrying = controls.retrying[root]
}

fn (worker BlobWorker) change_migration(root string, action string) ! {
	mut controls := worker.controls
	mut mutex := controls.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	pause := os.join_path(repository_layout_dir(root), 'blob-jobs', 'pause')
	match action {
		'start' {
			if controls.active[root] { return error_with_code('migration already active', 409) }
			checkpoint := os.join_path(os.dir(worker.request_path(root)), 'migration.json')
			if os.exists(checkpoint) && read_migration(checkpoint)!.verified_at > 0 {
				return error_with_code('migration already verified', 409)
			}
			if os.exists(pause) { return error_with_code('migration paused', 409) }
			atomic_write_bytes(worker.request_path(root), 'start'.bytes())!
			controls.active[root] = true
		}
		'pause' {
			if !controls.active[root] { return error_with_code('migration not active', 409) }
			atomic_write_bytes(pause, 'pause'.bytes())!
		}
		'resume' {
			if !os.exists(pause) { return error_with_code('migration not paused', 409) }
			if !controls.active[root] {
				atomic_write_bytes(worker.request_path(root), 'start'.bytes())!
				controls.active[root] = true
			}
			os.rm(pause)!
		}
		else { return error_with_code('unknown action', 400) }
	}
}

fn (backend BlobS3) clear_cache() ! {
	if backend.cache == '' || os.is_link(backend.cache) {
		return error_with_code('cache unavailable', 409)
	}
	mut guard := acquire_repository_lock(os.join_path(backend.cache, '.cache.lock'))!
	defer { guard.release() }
	for name in os.ls(backend.cache)! {
		if !valid_s3_digest(name) { continue }
		path := os.join_path(backend.cache, name)
		if !os.is_link(path) && os.is_file(path) { os.rm(path)! }
	}
}

pub fn control_blobs(location string, action string, sysadmin bool) ! {
	root := os.real_path(location)
	worker := blob_worker(root) or { return error_with_code('no blob store', 409) }
	if root !in worker.roots { return error_with_code('not mounted', 409) }
	if worker.roots.len > 1 && !sysadmin { return error_with_code('shared prefix', 403) }
	match action {
		'start', 'pause', 'resume' { worker.change_migration(root, action)! }
		'clear-cache' { worker.backend.clear_cache()! }
		'gc' {
			if !worker.gc_available() || !worker.reserve_collection() {
				return error_with_code('GC unavailable', 409)
			}
			spawn worker.run_collection('manual')
		}
		else { return error_with_code('unknown action', 400) }
	}
}
