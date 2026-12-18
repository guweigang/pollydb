module storage

import crypto.sha256
import os
import sync

// SQL connections, HTTP handlers and background seal jobs independently reopen
// repositories by path. Bind once before serving, never hold the lock during I/O.
@[heap]
struct BlobBackends {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	roots map[string]BlobS3
}

const blob_backends = &BlobBackends{}

struct BlobS3 {
	store AwsS3Store
	id    string
	cache string
	limit i64
}

pub fn mount_blob_s3(root string, store AwsS3Store, cache_dir string, limit i64) ! {
	if root == '' { return error('S3 blob storage requires a local repository') }
	path := os.real_path(root)
	creds := store.client.credentials
	id := sha256.hexhash([creds.endpoint, creds.bucket, store.prefix].join('\x00'))
	cache := if cache_dir == '' { '' } else { os.join_path(cache_dir, 'blob-v1', id) }
	if limit <= 0 { return error('invalid blob cache capacity') }
	backend := BlobS3{store, id, cache, limit}
	backend.cache_block('', [])!
	mut mounts := blob_backends
	mut mutex := mounts.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if path in mounts.roots { return error('duplicate blob store mount for repository') }
	mounts.roots[path] = backend
}

fn blob_s3(root string) ?BlobS3 {
	mut mounts := blob_backends
	mut mutex := mounts.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if mounts.roots.len == 0 { return none }
	return mounts.roots[os.real_path(root)] or { return none }
}

fn blob_backend_id(root string) string {
	if backend := blob_s3(root) { return backend.id }
	return ''
}

fn (backend BlobS3) fetch(digest string) ![]u8 {
	mut remote := backend.store
	obj := remote.get(blob_dir + '/' + digest, '')!
	if obj.status != .found || sha256.sum(obj.data).hex() != digest {
		return error('missing or corrupt S3 blob block')
	}
	return obj.data
}

fn (backend BlobS3) read(digest string) ![]u8 {
	if backend.cache == '' { return backend.fetch(digest) }
	path := os.join_path(backend.cache, digest)
	if !os.is_link(path) && !os.is_link(backend.cache) {
		if cached := os.read_bytes(path) {
			if sha256.sum(cached).hex() == digest {
				touch_blob_cache(path)
				return cached
			}
		}
	}
	data := backend.fetch(digest)!
	// A cache write failure must not make durable data unavailable.
	backend.cache_block(digest, data) or {}
	return data
}

fn (backend BlobS3) put(digest string, data []u8) ! {
	mut remote := backend.store
	// A duplicate key is only a success if its bytes match. A cache hit alone
	// is never proof that this content has been published to the bucket.
	if remote.put(blob_dir + '/' + digest, data, '')! == .condition_failed {
		backend.fetch(digest)!
	}
}
