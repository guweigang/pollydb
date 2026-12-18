module storage

import sync

pub struct NodeReadCacheStats {
pub:
	hits        u64
	misses      u64
	evictions   u64
	entries     int
	bytes       int
	byte_limit  int
	entry_limit int
}

// One cache per open node store. Reader copies, including concurrent
// published readers, share it. The file read happens outside this lock.
@[heap]
struct NodeReadCache {
	mutex       &sync.Mutex = sync.new_mutex()
	byte_limit  int         = 2 * 1024 * 1024
	entry_limit int         = 1024
mut:
	values    map[string][]u8
	order     []string
	head      int
	bytes     int
	hits      u64
	misses    u64
	evictions u64
}

fn (mut cache NodeReadCache) get(cid string) ?[]u8 {
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	value := cache.values[cid] or {
		cache.misses++
		return none
	}
	cache.hits++
	// Private immutable view. Eviction removes the reference without
	// recycling the buffer, so active scan frames remain valid.
	return value
}

fn (mut cache NodeReadCache) put(cid string, data []u8) {
	size := cid.len + data.len
	if size > cache.byte_limit || cache.entry_limit <= 0 { return }
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if cid in cache.values { return }
	if cache.order.len == 0 { cache.order = []string{len: cache.entry_limit} }
	for cache.values.len >= cache.entry_limit || cache.bytes + size > cache.byte_limit {
		key := cache.order[cache.head]
		cache.bytes -= key.len + cache.values[key].len
		cache.values.delete(key)
		cache.order[cache.head] = ''
		cache.head = (cache.head + 1) % cache.entry_limit
		cache.evictions++
	}
	cache.order[(cache.head + cache.values.len) % cache.entry_limit] = cid
	cache.values[cid] = data.clone()
	cache.bytes += size
}

pub fn (store PersistentNodeStore) read_cache_stats() NodeReadCacheStats {
	cache := store.read_cache or { return NodeReadCacheStats{} }
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	return NodeReadCacheStats{
		hits:        cache.hits
		misses:      cache.misses
		evictions:   cache.evictions
		entries:     cache.values.len
		bytes:       cache.bytes
		byte_limit:  cache.byte_limit
		entry_limit: cache.entry_limit
	}
}

// Keep borrowed bytes inside the layout. Public lookups and scans copy
// result keys and values before exposing them.
fn read_node_layout(cid []u8, mut store NodeByteStore) !NodeLayout {
	if mut store is PersistentNodeStore {
		return NodeLayout.from_bytes(store.read_bytes_view(cid)!)
	}
	return NodeLayout.from_bytes(store.get_bytes(cid)!)
}
