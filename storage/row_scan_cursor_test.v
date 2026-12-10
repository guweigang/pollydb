module storage

struct CountingScanStore {
mut:
	store      MemoryNodeStore
	reads      int
	fail_after int
}

fn (mut store CountingScanStore) get_bytes(cid []u8) ![]u8 {
	if store.fail_after > 0 && store.reads >= store.fail_after {
		return error('later leaf is unavailable')
	}
	store.reads++
	return store.store.get_bytes(cid)
}

fn test_byte_store_cursor_reads_only_the_active_leaf_path() ! {
	mut items := []KVPair{}
	for index in 0 .. 80 {
		items << KVPair{
			key:   'rows:${index:03}'.bytes()
			value: 'value-${index}'.bytes()
		}
	}
	tree := Tree.build(items, ChunkConfig{ min_size: 32, max_size: 64, mask: 0 })!
	mut store := CountingScanStore{ store: MemoryNodeStore.new() }
	for _, node in tree.nodes {
		store.store.put(node)!
	}

	mut restricted := ByteStorePrefixCursor.new(tree.root.cid, 'rows:'.bytes(), 1, mut store)!
	before := store.reads
	assert before < tree.nodes.len
	store.fail_after = before
	first, found := restricted.next(mut store)!
	assert found
	assert first.key.bytestr() == 'rows:000'
	_, more := restricted.next(mut store)!
	assert !more
	assert store.reads == before

	store.fail_after = 0
	mut full := ByteStorePrefixCursor.new(tree.root.cid, 'rows:'.bytes(), 0, mut store)!
	store.fail_after = store.reads
	mut failed := false
	for {
		_, available := full.next(mut store) or {
			assert err.msg() == 'later leaf is unavailable'
			failed = true
			break
		}
		if !available {
			break
		}
	}
	assert failed
}
