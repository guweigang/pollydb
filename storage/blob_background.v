module storage

import crypto.sha256
import json2
import os
import time

pub struct BlobMaintenanceOptions {
pub mut:
	migrate     bool
	concurrency int = 2
	rate        i64 = 52428800
	prune       bool
	prune_after i64 = 86400
	gc          bool
	exclusive   bool
	interval    i64 = 21600
	grace       i64 = 86400
	quarantine  i64 = 86400
	batch       int = 1000
}

struct BlobWorker {
	controls &BlobControls
	roots   []string
	backend BlobS3
	dir     string
	jobs    BlobMaintenanceOptions
}

pub fn start_blob_jobs(locations []string, jobs BlobMaintenanceOptions) ! {
	roots := locations.map(os.real_path(it))
	if roots.len == 0 && !jobs.gc && !jobs.migrate { return }
	if roots.len == 0 { return error('no blob job roots') }
	backend := blob_s3(roots[0]) or { return error('missing blob mount') }
	if jobs.gc && (!jobs.exclusive || backend.store.prefix == '') {
		return error('automatic GC needs a dedicated non-empty prefix and exclusive_prefix=true')
	}
	dir := blob_job_dir(roots, backend.id)
	worker := BlobWorker{&BlobControls{}, roots, backend, dir, jobs}
	mut monitor := blob_monitor
	mut guard := monitor.mutex
	guard.@lock()
	defer { guard.unlock() }
	for root in roots {
		if root in monitor.workers { return error('duplicate blob worker') }
	}
	if worker.gc_available() {
		os.mkdir_all(dir)!
		mut fence := blob_fence
		mut fence_guard := fence.mutex
		fence_guard.@lock()
		fence.enabled = true
		fence_guard.unlock()
	}
	mut controls := worker.controls
	controls.policy = BlobPolicy{backend.limit, jobs.gc, jobs.interval, jobs.quarantine}
	path := os.join_path(dir,'policy.json')
	if os.is_file(path) {
		worker.set_policy(json2.decode[BlobPolicy](os.read_file(path)!)!,false)!
	}
	for root in roots {
		monitor.workers[root] = worker
		controls.active[root] = jobs.migrate || os.exists(worker.request_path(root))
	}
	if worker.gc_available() { spawn worker.gc_loop() }
	spawn worker.migration_loop()
}

struct QuarantinedBlob {
	etag  string
	since i64
	bytes i64
}

fn (worker BlobWorker) gc_loop() {
	mut last := i64(0)
	for {
		p := worker.policy()
		if p.automatic && time.utc().unix() - last >= p.interval && worker.reserve_collection() {
			worker.run_collection('auto')
			last = time.utc().unix()
		}
		time.sleep(time.second)
	}
}

fn (worker BlobWorker) gc_pass(source string) ! {
	path := os.join_path(worker.dir, 'quarantine.json')
	quarantine := worker.policy().quarantine
	mut previous := map[string]QuarantinedBlob{}
	if os.exists(path) {
		previous = json2.decode[map[string]QuarantinedBlob](os.read_file(path)!)!
	}
	mut fence := blob_fence
	fence.begin_scan()
	defer { fence.end_scan() }
	candidates, retained := blob_candidates(worker.roots, worker.backend.store, worker.jobs.grace)!
	mut next := map[string]QuarantinedBlob{}
	now := time.utc().unix()
	mut deleted := 0
	for item in candidates {
		old := previous[item.digest] or { QuarantinedBlob{item.etag, now, item.size} }
		if !fence.reserve(item.digest) { continue }
		if deleted < worker.jobs.batch && old.etag == item.etag && old.since > 0
			&& now - old.since >= quarantine {
			recorded_delete(worker.backend.store, worker.dir, item, source) or {
				fence.finish_delete()
				return err
			}
			deleted++
		} else {
			next[item.digest] = if old.etag == item.etag && old.since > 0 && old.since <= now {
				old
			} else {
				QuarantinedBlob{item.etag, now, item.size}
			}
		}
		fence.finish_delete()
	}
	atomic_write_bytes(path, json2.encode(next).bytes())!
	println('blob-gc retained=${retained} quarantined=${next.len} deleted=${deleted}')
}

struct MigrationCheckpoint {
mut:
	cursor      string
	files       i64
	bytes       i64
	verified_at i64
	pruned      bool
}

fn (worker BlobWorker) migration_loop() {
	for {
		for root in worker.roots {
			if !worker.migration_enabled(root) { continue }
			mut failed := false
			finished := worker.run_migration(root) or {
				failed = true
				eprintln('blob-migrate: ${err}')
				false
			}
			mut controls := worker.controls
			mut mutex := controls.mutex
			mutex.@lock()
			controls.retrying[root] = failed
			if finished {
				controls.active[root] = false
				if os.exists(worker.request_path(root)) { os.rm(worker.request_path(root)) or {} }
			}
			mutex.unlock()
		}
		time.sleep(2 * time.second)
	}
}

fn read_migration(path string) !MigrationCheckpoint {
	return json2.decode[MigrationCheckpoint](os.read_file(path)!)!
}

fn (worker BlobWorker) run_migration(root string) !bool {
	mut guard := acquire_repository_lock(repository_lock_path(root, 'blob-copy.lock')!)!
	defer { guard.release() }
	return worker.resume_root(root)
}

fn (worker BlobWorker) resume_root(root string) !bool {
	dir := os.join_path(repository_layout_dir(root), blob_dir)
	if os.is_link(dir) { return error('refusing linked blob directory') }
	if !os.exists(dir) { return true }
	checkpoint := os.join_path(repository_layout_dir(root), 'blob-jobs', worker.backend.id, 'migration.json')
	pause := os.join_path(repository_layout_dir(root), 'blob-jobs', 'pause')
	mut state := MigrationCheckpoint{}
	if os.exists(checkpoint) {
		state = read_migration(checkpoint)!
	}
	pruning := state.verified_at > 0
	if pruning {
		if !worker.jobs.migrate || !worker.jobs.prune || state.pruned { return true }
		if time.utc().unix() - state.verified_at < worker.jobs.prune_after { return false }
	}
	names := os.ls(dir)!.filter(valid_s3_digest(it) && it > state.cursor).sorted()
	for i := 0; i < names.len; i += worker.jobs.concurrency {
		if os.exists(pause) { return false }
		mut timer := time.new_stopwatch()
		mut tasks := []thread !i64{}
		end := if i + worker.jobs.concurrency < names.len {
			i + worker.jobs.concurrency
		} else {
			names.len
		}
		for name in names[i..end] {
			tasks << spawn worker.copy_block(root, name, pruning)
		}
		mut bytes := i64(0)
		mut failure := ''
		for task in tasks {
			bytes += task.wait() or {
				failure = err.msg()
				i64(0)
			}
		}
		if failure != '' { return error(failure) }
		state.cursor = names[end - 1]
		if !pruning {
			state.files += end - i
			state.bytes += bytes
		}
		atomic_write_bytes(checkpoint, json2.encode(state).bytes())!
		delay := bytes * time.second / worker.jobs.rate - timer.elapsed()
		if delay > 0 { time.sleep(delay) }
	}
	state.cursor = ''
	if pruning { state.pruned = true } else { state.verified_at = time.utc().unix() }
	atomic_write_bytes(checkpoint, json2.encode(state).bytes())!
	println('blob-migrate files=${state.files} bytes=${state.bytes} pruned=${state.pruned}')
	return !worker.jobs.migrate || !worker.jobs.prune || state.pruned
}

fn (worker BlobWorker) copy_block(root string, digest string, pruning bool) !i64 {
	path := blob_path(root, digest)
	if os.is_link(path) || !os.is_file(path) { return error('invalid local blob: ' + digest) }
	data := os.read_bytes(path)!
	if sha256.sum(data).hex() != digest { return error('corrupt local blob: ' + digest) }
	mut pins := BlobPins{}
	pins.protect(digest)
	defer { pins.release() }
	worker.backend.ensure_remote(digest, data)!
	if pruning {
		if os.is_link(path) || sha256.sum(os.read_bytes(path)!).hex() != digest {
			return error('local blob changed: ' + digest)
		}
		os.rm(path)!
	}
	return data.len
}
