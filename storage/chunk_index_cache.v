module storage

import core
import os
import sync

struct ChunkIndexVersion {
	device u64
	inode u64
	size u64
	mtime_sec i64
	mtime_nsec i64
	ctime_sec i64
	ctime_nsec i64
}

@[heap]
struct ChunkIndexSnapshot {
	version ChunkIndexVersion
	write_offset u64
	records []ChunkIndexRecord
	payload []u8
}

@[heap]
struct ChunkIndexCache {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	snapshots core.FifoCache[&ChunkIndexSnapshot] = core.FifoCache[&ChunkIndexSnapshot]{
		capacity: 8
	}
}

const chunk_index_cache = &ChunkIndexCache{}
const max_cached_chunk_index_file_bytes = 16 * 1024 * 1024

fn cached_chunk_index(path string, version ChunkIndexVersion, write_offset u64) ?&ChunkIndexSnapshot {
	mut cache := chunk_index_cache
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	snapshot := cache.snapshots.get(path) or { return none }
	if snapshot.version != version || snapshot.write_offset != write_offset {
		return none
	}
	return snapshot
}

fn cache_chunk_index(path string, snapshot &ChunkIndexSnapshot) {
	mut cache := chunk_index_cache
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	cache.snapshots.put(path, snapshot)
}

pub fn chunk_index_cache_len() int {
	mut cache := chunk_index_cache
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	return cache.snapshots.len()
}

fn (mut store ChunkStore) load_index_snapshot() !bool {
	path := chunk_store_index_path(store.path)
	if !os.exists(path) {
		return false
	}
	$if linux || darwin {
		mut file := os.open(path)!
		defer { file.close() }
		if version := chunk_index_file_version(file.fd) {
			if version.size <= max_cached_chunk_index_file_bytes {
				if snapshot := cached_chunk_index(path, version, store.write_offset) {
					store.index_base = snapshot.records
					store.index_base_payload = snapshot.payload
					return true
				}
				data := file.read_bytes(int(version.size))
				after := chunk_index_file_version(file.fd) or { return false }
				if after != version || u64(data.len) != version.size {
					return false
				}
				if !store.decode_index_snapshot(data) {
					// Recovery opens are serialized by the repository I/O lock.
					os.rm(path) or {}
					return false
				}
				cache_chunk_index(path, &ChunkIndexSnapshot{
					version: version
					write_offset: store.write_offset
					records: store.index_base
					payload: store.index_base_payload
				})
				return true
			}
		}
	}
	if store.decode_index_snapshot(os.read_bytes(path)!) {
		return true
	}
	os.rm(path) or {}
	return false
}
