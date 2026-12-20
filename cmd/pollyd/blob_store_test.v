module main

import os
import rand

fn test_blob_store_selects_only_explicit_local_repositories() ! {
	dir := os.join_path(os.temp_dir(), 'pollyd-hybrid-${rand.uuid_v4()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'pollyd.toml')
	base := '[blob_store]
'
	for value in ['backend="local"',
		'backend="s3"
region="us-east-1"
bucket="fixture-bucket"
prefix="content/"
cache_dir="cache"
databases=["assets"]'] {
		os.write_file(path, base + value)!
		opts := parse_daemon_options(['--config', path, '--db', 'assets=pollytree:' + os.join_path(dir, 'repo'), '--db', 'other=memory'])!
		if value.contains('local') {
			assert blob_roots(opts)!.len == 0
		} else {
			assert opts.blob_store.uri == 's3://fixture-bucket/content'
			assert opts.blob_store.cache_dir == os.join_path(dir, 'cache')
			assert blob_roots(opts)! == [os.join_path(dir, 'repo')]
		}
	}
	for extra in ['cache_max_bytes=0', 'cache_max_bytes=10', 'gc_grace_seconds=-1',
		'databases=["absent"]', 'databases=["other"]', 'databases=[]', 'databases=["assets","assets"]',
		'prefix="../bad"', 'uri="s3://conflict"', 'secret="literal"',
		'databases=["assets"]
[s3]
uri="s3://fixture-bucket"
cache_dir="local"
region="us-east-1"
databases=["assets"]'] {
		os.write_file(path, base + 'backend="s3"
region="us-east-1"
bucket="fixture-bucket"
' + extra)!
		opts := parse_daemon_options(['--config', path, '--db', 'assets=pollytree:' + os.join_path(dir, 'repo'), '--db', 'other=memory']) or { continue }
		blob_roots(opts) or { continue }
		assert false, 'accepted invalid blob_store config: ${extra}'
	}
}

fn test_blob_jobs_require_explicit_gc_ownership_and_bounded_options() ! {
	dir := os.join_path(os.temp_dir(), 'pollyd-jobs-${rand.uuid_v4()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'pollyd.toml')
	base := '[blob_store]
backend="s3"
region="us-east-1"
bucket="fixture-bucket"
'
	for extra in ['[blob_store.gc]
enabled=true
exclusive_prefix=true', 'prefix="a"
[blob_store.gc]
enabled=true', '[blob_store.gc]
interval_seconds=0', '[blob_store.gc]
quarantine_seconds=-1', '[blob_store.gc]
enabled=1', '[blob_store.migration]
concurrency=17', '[blob_store.migration]
max_bytes_per_second=0', '[blob_store.migration]
prune_local=1'] {
		os.write_file(path, base + extra)!
		parse_daemon_options(['--config', path, '--db', 'assets=pollytree:' + os.join_path(dir, 'repo'), '--db', 'other=memory']) or { continue }
		assert false, 'accepted invalid blob job options: ${extra}'
	}
	os.write_file(path, base)!
	defaults := parse_daemon_options(['--config', path, '--db', 'assets=pollytree:' + os.join_path(dir, 'repo'), '--db', 'other=memory'])!.blob_store.jobs
	assert !defaults.gc && !defaults.migrate && !defaults.prune
}
