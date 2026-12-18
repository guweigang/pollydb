module storage

import crypto.sha256
import json2
import sync
import time

// Limit background scans across all databases. Successful jobs leave only
// the durable sealed session. A restart can safely repeat an unfinished scan.
@[heap]
struct BlobJobs {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	active map[string]bool
	failed map[string]i64
}

const blob_jobs = &BlobJobs{}

fn run_blob_job(root string, id string, target S3MultipartTarget, completion S3MultipartComplete, key string) {
	mut repo := S3MultipartRepository.new(root, none)
	mut failed := false
	repo.seal_blob(id, target, completion) or { failed = true }
	mut jobs := blob_jobs
	mut mutex := jobs.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	jobs.active.delete(key)
	if failed { jobs.failed[key] = time.utc().unix() + 300 }
}

// An empty ticket means that verification is queued or still running.
pub fn (mut repo S3MultipartRepository) poll_blob(id string, target S3MultipartTarget, completion S3MultipartComplete) !BlobUpload {
	if repo.remote != none { return error_with_code('local BLOB storage required', 400) }
	session, _ := repo.load_session(id, target)!
	if session.state == 'sealed' { return repo.seal_blob(id, target, completion) }
	if session.state != 'open' || !session.session_staging {
		return error_with_code('invalid upload state', 409)
	}
	session.select_parts(completion.parts)!
	key := sha256.hexhash(json2.encode([repo.root, id, json2.encode(target), json2.encode(completion)]))
	mut jobs := blob_jobs
	mut mutex := jobs.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	for k, expiry in jobs.failed {
		if expiry <= time.utc().unix() { jobs.failed.delete(k) }
	}
	if key in jobs.failed {
		jobs.failed.delete(key)
		return error_with_code('BLOB verification failed', 400)
	}
	if key !in jobs.active && jobs.active.len < 2 {
		jobs.active[key] = true
		spawn run_blob_job(repo.root, id, target, completion, key)
	}
	return BlobUpload{}
}
