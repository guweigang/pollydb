module storage

import os
import time

struct BlobCacheEntry {
	path     string
	size     i64
	accessed i64
}

// Cache files are expendable, unlike repository object-blobs. Serialize
// admission across processes and reserve space before the atomic rename.
fn (backend BlobS3) cache_block(digest string, data []u8) ! {
	if backend.cache == '' || data.len > backend.limit { return }
	os.mkdir_all(backend.cache)!
	if os.is_link(backend.cache) { return error('invalid blob cache directory') }
	lock_path := os.join_path(backend.cache, '.cache.lock')
	mut guard := acquire_repository_lock(lock_path)!
	defer { guard.release() }
	mut entries := []BlobCacheEntry{}
	mut used := i64(0)
	for name in os.ls(backend.cache)! {
		if !valid_s3_digest(name) || name == digest { continue }
		path := os.join_path(backend.cache, name)
		if os.is_link(path) || !os.is_file(path) { continue }
		size := i64(os.file_size(path))
		used += size
		entries << BlobCacheEntry{path, size, os.file_last_mod_unix(path)}
	}
	if used > backend.limit - data.len {
		entries.sort(a.accessed < b.accessed)
		for item in entries {
			os.rm(item.path)!
			used -= item.size
			if used <= backend.limit - data.len { break }
		}
	}
	if digest != '' { atomic_write_bytes(os.join_path(backend.cache, digest), data)! }
}

fn touch_blob_cache(path string) {
	now := time.utc().unix()
	os.utime(path, now, now) or {}
}
