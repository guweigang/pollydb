module core

// FifoCache is owned by one session and evicts the oldest inserted entry.
pub struct FifoCache[T] {
pub:
	capacity int
mut:
	values map[string]T
	keys   []string
	next   int
}

pub fn (cache &FifoCache[T]) get(key string) ?T {
	return cache.values[key] or { return none }
}

pub fn (cache &FifoCache[T]) len() int {
	return cache.values.len
}

pub fn (mut cache FifoCache[T]) put(key string, value T) {
	if cache.capacity <= 0 {
		return
	}
	if key !in cache.values {
		if cache.keys.len < cache.capacity {
			cache.keys << key
		} else {
			cache.values.delete(cache.keys[cache.next])
			cache.keys[cache.next] = key
			cache.next = (cache.next + 1) % cache.capacity
		}
	}
	cache.values[key] = value
}
