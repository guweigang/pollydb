module storage

fn test_node_bounds_match_linear_search_at_threshold_and_binary_edges() ! {
	for n in [1, 3, 4, 5, 16, 128] {
		mut items := []KVPair{}
		for i in 0 .. n {
			items << KVPair{ key: [u8(0), u8(2 * i), u8(255)], value: [u8(i)] }
		}
		layout := NodeLayout.from_bytes(serialize_leaf_node(items)!)!
		mut probes := [][]u8{}
		probes << []u8{}
		probes << [u8(255)]
		for item in items {
			probes << item.key[..2]
			probes << item.key
			mut extended := item.key.clone()
			extended << u8(0)
			probes << extended
		}
		for key in probes {
			mut lower := 0
			for lower < n && compare_key_bytes(items[lower].key, key) < 0 { lower++ }
			mut upper := lower
			if upper < n && items[upper].key == key { upper++ }
			assert layout.bound_index(key, false) == lower
			assert layout.bound_index(key, true) == upper
			assert layout.choose_child_index_for_key(key) == if upper == 0 { 0 } else { upper - 1 }
		}
	}
}

fn test_node_search_crosses_leaf_boundaries_in_both_directions() ! {
	mut items := []KVPair{}
	for i in 0 .. 531 {
		items << KVPair{ key: 'p:${2 * i:04}'.bytes(), value: 'payload-${i}'.bytes() }
	}
	tree := Tree.build_sorted(items, ChunkConfig{ min_size: 256, max_size: 256 })!
	assert tree.root_node()!.level > 1
	mut store := MemoryNodeStore.new()
	store.put_tree(tree)!
	for i, item in items {
		assert tree.get(item.key)! == item
		assert Tree.lookup_in_store(tree.root.cid, item.key, mut store)! == item
		assert Tree.lookup_in_byte_store(tree.root.cid, item.key, mut store)! == item
		if i == 0 { continue }
		gap := 'p:${2 * i - 1:04}'.bytes()
		if _ := tree.get(gap) {
			assert false
		}
		assert tree.lower_bound(gap)! == item
		assert tree.upper_bound(items[i - 1].key)! == item
		assert Tree.lower_bound_in_byte_store_with_stats(tree.root.cid, gap, mut store)!.item == item
	}
	for i in [0, 1, 22, 130, 300, 529] {
		start := items[i].key
		stop := if i + 117 < items.len { i + 117 } else { items.len }
		end := if stop == items.len { []u8{} } else { items[stop].key }
		expected := items[i..stop]
		assert Tree.count_range_in_byte_store(tree.root.cid, start, end, mut store)! == expected.len
		assert Tree.ordered_scan_in_byte_store(tree.root.cid, start, end, 0, false, mut store)! == expected
		assert Tree.ordered_scan_in_byte_store(tree.root.cid, start, end, 0, true, mut store)! == expected.reverse()
		assert Tree.prefix_scan_in_byte_store(tree.root.cid, start, 'p:'.bytes(), expected.len, mut store)! == expected
		assert Tree.suffix_scan_in_byte_store(tree.root.cid, start, 'p:'.bytes(), expected.len, mut store)! == expected.map(it.key[2..])
	}
	assert Tree.count_range_in_byte_store(tree.root.cid, items[4].key, items[2].key, mut store)! == 0
}
