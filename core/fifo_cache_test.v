module core

fn test_fifo_cache_distinguishes_missing_keys_and_evicts_oldest_entries() {
	mut cache := FifoCache[int]{ capacity: 2 }
	assert cache.get('first') == none
	cache.put('first', 0)
	cache.put('second', 2)
	assert (cache.get('first') or { -1 }) == 0
	cache.put('first', 1)
	assert (cache.get('first') or { -1 }) == 1
	cache.put('third', 3)
	assert cache.get('first') == none
	assert (cache.get('second') or { -1 }) == 2
	cache.put('fourth', 4)
	assert cache.get('second') == none
	assert (cache.get('third') or { -1 }) == 3
}
