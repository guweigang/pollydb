module storage

import crypto.sha256
import json2
import os
import time
import sync

// Managed repositories can be added while the listener is running.
@[heap]
struct BlobMonitor {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	workers map[string]BlobWorker
}

const blob_monitor = &BlobMonitor{}

fn blob_worker(root string) ?BlobWorker {
	mut guard := blob_monitor.mutex
	guard.@lock()
	defer { guard.unlock() }
	return blob_monitor.workers[os.real_path(root)] or { return none }
}

fn blob_job_dir(roots []string, id string) string {
	group := sha256.hexhash(roots.map(os.real_path(it)).sorted().join('\x00'))
	return os.join_path(repository_layout_dir(roots[0]), 'blob-jobs', id, group)
}

struct CollectionEvent {
	at     i64
	digest string
	bytes  i64
	result string
	source string
}

fn read_events(path string) ![]CollectionEvent {
	if !os.exists(path) { return []CollectionEvent{} }
	return json2.decode[[]CollectionEvent](os.read_file(path)!)!
}

// Persist an attempt before sending DELETE. A crash or ambiguous network
// outcome must not be reported as confirmed reclamation.
fn recorded_delete(store AwsS3Store, dir string, item BlobCandidate, source string) ! {
	path := os.join_path(dir, 'collection.json')
	mut events := read_events(path)!
	if events.len >= 200 { events = events[..199].clone() }
	events.prepend(CollectionEvent{time.utc().unix(), item.digest, item.size, 'unknown', source})
	atomic_write_bytes(path, json2.encode(events).bytes())!
	status := delete_candidate(store, item)!
	result := match status {
		200, 204 { 'deleted' }
		404 { 'missing' }
		else { 'failed' }
	}
	events[0] = CollectionEvent{ ...events[0], result: result }
	atomic_write_bytes(path, json2.encode(events).bytes())!
	if result == 'failed' { return error('conditional blob deletion failed: HTTP ${status}') }
}

struct IsolatedBlock {
	digest string
	since  i64
	bytes  i64
}

struct BlobStatus {
mut:
	mode               string = 'local'
	local_files        i64
	local_bytes        i64
	cache_limit        i64
	cache_bytes        i64
	cache_files        i64
	migration          string = 'disabled'
	verified_files     i64
	verified_bytes     i64
	total_files        i64
	total_bytes        i64
	verified_at        i64
	migration_active   bool
	migration_retrying bool
	gc_available       bool
	gc_running         bool
	gc_finished        i64
	gc_result          string
	gc_enabled         bool
	quarantine_seconds i64
	quarantine_count   int
	quarantine         []IsolatedBlock
	history_count      int
	history            []CollectionEvent
}

fn blob_usage(dir string) !(i64, i64) {
	if dir == '' || !os.exists(dir) { return 0, 0 }
	if os.is_link(dir) { return error('invalid blob directory') }
	mut files, mut bytes := i64(0), i64(0)
	for name in os.ls(dir)! {
		if !valid_s3_digest(name) { continue }
		path := os.join_path(dir, name)
		if os.is_link(path) || !os.is_file(path) { continue }
		files++
		bytes += i64(os.file_size(path))
	}
	return files, bytes
}

pub fn blob_status(root string, offset int, history_offset int, sysadmin bool) !string {
	if offset < 0 || history_offset < 0 { return error('invalid offset') }
	mut status := BlobStatus{}
	status.local_files, status.local_bytes = blob_usage(os.join_path(repository_layout_dir(root), blob_dir))!
	backend := blob_s3(root) or { return json2.encode(status) }
	worker := blob_worker(root) or { return error('missing blob worker') }
	if worker.roots.len > 1 && !sysadmin { return error_with_code('shared prefix', 403) }
	status.mode = 'hybrid'
	worker.migration_state(os.real_path(root), mut status)
	if backend.cache != '' {
		status.cache_limit = backend.limit
		status.cache_files, status.cache_bytes = blob_usage(backend.cache)!
	}
	jobs := os.join_path(repository_layout_dir(root), 'blob-jobs')
	checkpoint := os.join_path(jobs, backend.id, 'migration.json')
	mut state := MigrationCheckpoint{}
	if os.exists(checkpoint) {
		state = json2.decode[MigrationCheckpoint](os.read_file(checkpoint)!)!
	}
	status.verified_files = state.files
	status.verified_bytes = state.bytes
	status.verified_at = state.verified_at
	status.total_files = if state.verified_at > 0 { state.files } else { status.local_files }
	status.total_bytes = if state.verified_at > 0 { state.bytes } else { status.local_bytes }
	status.migration = if state.pruned {
		'pruned'
	} else if state.verified_at > 0 && (!worker.jobs.prune || !worker.jobs.migrate) {
		'verified'
	} else if os.exists(os.join_path(jobs, 'pause')) {
		'paused'
	} else if !status.migration_active {
		'disabled'
	} else if state.verified_at > 0 {
		'pruning'
	} else if status.local_files == 0 {
		'empty'
	} else {
		'running'
	}
	status.gc_enabled = worker.policy().automatic
	status.quarantine_seconds = worker.policy().quarantine
	path := os.join_path(worker.dir, 'quarantine.json')
	if os.exists(path) {
		blocks := json2.decode[map[string]QuarantinedBlob](os.read_file(path)!)!
		status.quarantine_count = blocks.len
		for i, key in blocks.keys().sorted() {
			if i < offset { continue }
			if status.quarantine.len >= 25 { break }
			item := blocks[key]
			status.quarantine << IsolatedBlock{key, item.since, item.bytes}
		}
	}
	events := read_events(os.join_path(worker.dir, 'collection.json'))!
	status.history_count = events.len
	for i, event in events {
		if i < history_offset { continue }
		if status.history.len >= 25 { break }
		status.history << event
	}
	return json2.encode(status)
}
