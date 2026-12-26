module storage

import core
import os
import sync

struct ChunkIndexVersion {
	device     u64
	inode      u64
	size       u64
	mtime_sec  i64
	mtime_nsec i64
	ctime_sec  i64
	ctime_nsec i64
}

@[heap]
struct ChunkIndexSnapshot {
	version           ChunkIndexVersion
	has_delta         bool
	delta_version     ChunkIndexVersion
	base_write_offset u64
	write_offset      u64
	records           []ChunkIndexRecord
	delta             []ChunkIndexRecord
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
const max_cached_chunk_index_file_bytes = 64 * 1024 * 1024

fn cached_chunk_index(path string, version ChunkIndexVersion, has_delta bool, delta_version ChunkIndexVersion, write_offset u64) ?&ChunkIndexSnapshot {
	mut cache := chunk_index_cache
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	snapshot := cache.snapshots.get(path) or { return none }
	if snapshot.version != version || snapshot.has_delta != has_delta
		|| (has_delta && snapshot.delta_version != delta_version)
		|| snapshot.write_offset != write_offset {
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

fn invalidate_chunk_index_cache(chunk_path string) {
	index_path := chunk_store_index_path(chunk_path)
	mut cache := chunk_index_cache
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	cache.snapshots.put(index_path, &ChunkIndexSnapshot{})
}

fn (store ChunkStore) publish_index_cache_after_persist(index_path string, delta_path string, has_delta bool) {
	$if linux || darwin {
		mut base_file := os.open(index_path) or { return }
		defer { base_file.close() }
		base_ver := chunk_index_file_version(base_file.fd) or { return }
		if base_ver.size > max_cached_chunk_index_file_bytes {
			return
		}
		mut delta_ver := ChunkIndexVersion{}
		if has_delta {
			mut delta_file := os.open(delta_path) or { return }
			defer { delta_file.close() }
			delta_ver = chunk_index_file_version(delta_file.fd) or { return }
			if base_ver.size + delta_ver.size > max_cached_chunk_index_file_bytes {
				return
			}
		}
		cache_chunk_index(index_path, &ChunkIndexSnapshot{
			version:           base_ver
			has_delta:         has_delta
			delta_version:     delta_ver
			base_write_offset: store.index_base_write_offset
			write_offset:      store.write_offset
			records:           store.index_base
			delta:             store.index_delta
		})
	}
}

fn (mut store ChunkStore) load_index_snapshot() !bool {
	path := chunk_store_index_path(store.path)
	delta_path := chunk_store_delta_path(store.path)
	if !os.exists(path) {
		if os.exists(delta_path) {
			os.rm(delta_path) or {}
		}
		return false
	}
	$if linux || darwin {
		mut file := os.open(path)!
		defer { file.close() }
		if version := chunk_index_file_version(file.fd) {
			mut has_delta := false
			mut delta_version := ChunkIndexVersion{}
			mut delta_file_opt := ?os.File(none)
			if os.exists(delta_path) {
				if mut df := os.open(delta_path) {
					if dv := chunk_index_file_version(df.fd) {
						if dv.size > 0 {
							has_delta = true
							delta_version = dv
							delta_file_opt = df
						} else {
							df.close()
						}
					} else {
						df.close()
					}
				}
			}
			defer {
				if mut df := delta_file_opt {
					df.close()
				}
			}
			total_size := version.size + if has_delta { delta_version.size } else { u64(0) }
			if total_size <= max_cached_chunk_index_file_bytes {
				if snapshot := cached_chunk_index(path, version, has_delta, delta_version, store.write_offset) {
					store.index_base = snapshot.records
					store.index_delta = snapshot.delta
					store.index_base_write_offset = snapshot.base_write_offset
					store.index_delta_write_offset = snapshot.write_offset
					return true
				}
				mut delta_data := []u8{}
				if has_delta {
					if mut df := delta_file_opt {
						delta_data = df.read_bytes(int(delta_version.size))
						after_delta := chunk_index_file_version(df.fd) or { return false }
						if after_delta != delta_version || u64(delta_data.len) != delta_version.size {
							return false
						}
					}
				}
				if !store.decode_index_snapshot_streaming(mut file, version.size, delta_data) {
					// If the file changed concurrently during streaming read, fall back cleanly without deleting it.
					after_err := chunk_index_file_version(file.fd) or { return false }
					if after_err != version {
						return false
					}
					// Recovery opens are serialized by the repository I/O lock.
					os.rm(path) or {}
					if os.exists(delta_path) {
						os.rm(delta_path) or {}
					}
					return false
				}
				after := chunk_index_file_version(file.fd) or { return false }
				if after != version {
					return false
				}
				cache_chunk_index(path, &ChunkIndexSnapshot{
					version:           version
					has_delta:         has_delta && store.index_delta.len > 0
					delta_version:     delta_version
					base_write_offset: store.index_base_write_offset
					write_offset:      store.write_offset
					records:           store.index_base
					delta:             store.index_delta
				})
				return true
			}
		}
	}
	mut base_file := os.open(path)!
	base_size := os.file_size(path)
	delta_data := if os.exists(delta_path) { os.read_bytes(delta_path) or { []u8{} } } else { []u8{} }
	valid := store.decode_index_snapshot_streaming(mut base_file, base_size, delta_data)
	// Windows cannot remove the index while this read handle is open.
	base_file.close()
	if valid {
		return true
	}
	os.rm(path) or {}
	if os.exists(delta_path) {
		os.rm(delta_path) or {}
	}
	return false
}
