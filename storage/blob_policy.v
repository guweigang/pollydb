module storage

import os
import json2

pub struct BlobPolicy {
pub:
	cache_bytes i64
	automatic   bool
	interval    i64
	quarantine  i64
}

fn (worker BlobWorker) policy() BlobPolicy {
	mut mutex := worker.controls.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	return worker.controls.policy
}

fn (worker BlobWorker) set_policy(p BlobPolicy, persist bool) ! {
	if worker.roots.len != 1 || p.cache_bytes < 1048576 || p.cache_bytes > i64(1) << 40
		|| p.interval < 60 || p.interval > 31536000 || p.quarantine < 3600 || p.quarantine > 31536000
		|| (p.automatic && !worker.gc_available()) {
		return error('invalid or shared storage policy')
	}
	root := worker.roots[0]
	backend := BlobS3{ ...worker.backend, limit: p.cache_bytes }
	backend.cache_block('', [])!
	if persist {
		atomic_write_bytes(os.join_path(worker.dir, 'policy.json'), json2.encode(p).bytes())!
	}
	mut mounts := blob_backends
	mut guard := mounts.mutex
	guard.@lock()
	mounts.roots[root] = backend
	guard.unlock()
	mut controls := worker.controls
	mut mutex := controls.mutex
	mutex.@lock()
	controls.policy = p
	mutex.unlock()
}

pub fn update_blob_policy(root string, p BlobPolicy) ! {
	worker := blob_worker(root) or { return error('no hybrid storage') }
	worker.set_policy(p, true)!
}

pub fn current_blob_policy(root string) ?BlobPolicy {
	worker := blob_worker(root) or { return none }
	if worker.roots.len != 1 { return none }
	return worker.policy()
}
