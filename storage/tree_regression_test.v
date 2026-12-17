module storage

import os
import rand

fn multi_leaf_fixture() !(Tree, TypedRowCodec, ChunkConfig) {
	codec := TypedRowCodec.new(TableDef.new('numbers', [ColumnDef.new('id', .i64_, false)!], ['id'])!)
	mut row := TypedRowData.new()
	row.set('id', i64(1))
	value := codec.encode(row)!
	mut items := []KVPair{}
	for i in 0 .. 100 {
		items << KVPair{ key: 'k${i * 2:03}'.bytes(), value: value }
	}
	// Exactly four records per bulk leaf, with gaps between successive keys.
	size := 4 * (8 + items[0].key.len + value.len)
	cfg := ChunkConfig{ min_size: size, max_size: size }
	return Tree.build_sorted_bulk(items, cfg)!, codec, cfg
}

fn test_byte_store_scans_propagate_missing_leaf() ! {
	tree, codec, _ := multi_leaf_fixture()!
	root := tree.root.cid
	mut store := MemoryNodeStore.new()
	store.put_tree(tree)!
	prefix := 'k'.bytes()
	assert Tree.ordered_scan_in_byte_store(root, [], [], 0, false, mut store)!.len == 100
	assert Tree.ordered_scan_in_byte_store(root, [], [], 0, true, mut store)!.len == 100
	assert Tree.sum_i64_column_range_in_byte_store(root, [], [], codec, 'id', mut store)! == 100
	leaves := tree.leaf_refs()!
	missing := leaves[1].cid
	store.nodes.delete(missing)
	expected := 'node not found: ${missing}'
	for reverse in [false, true] {
		if _ := Tree.ordered_scan_in_byte_store(root, [], [], 0, reverse, mut store) {
			assert false
		} else {
			assert err.msg() == expected
		}
	}
	if _ := Tree.lower_bound_in_byte_store_with_stats(root, 'k007'.bytes(), mut store) {
		assert false
	} else {
		assert err.msg() == expected
	}
	if _ := Tree.prefix_scan_in_byte_store(root, prefix, prefix, 0, mut store) {
		assert false
	} else {
		assert err.msg() == expected
	}
	if _ := Tree.suffix_scan_in_byte_store(root, prefix, prefix, 0, mut store) {
		assert false
	} else {
		assert err.msg() == expected
	}
	if _ := Tree.sum_i64_column_range_in_byte_store(root, [], [], codec, 'id', mut store) {
		assert false
	} else {
		assert err.msg() == expected
	}
	if _ := Tree.next_leaf_start_keys_in_byte_store(root, [], [], mut store) {
		assert false
	} else {
		assert err.msg() == expected
	}
}

fn reload_fixture(tree Tree) !Tree {
	path := os.join_path(os.temp_dir(), 'pollytree-reload-${rand.uuid_v4()}')
	defer {
		os.rm(path) or {}
		os.rm('${path}.idx') or {}
	}
	mut writer := PersistentNodeStore.open(path)!
	{
		defer {
			writer.close()
		}
		writer.put_tree(tree)!
		writer.checkpoint()!
	}
	mut store := PersistentNodeStore.open(path)!
	defer {
		store.close()
	}
	return Tree.load(tree.root.cid, mut store)
}

fn test_append_checks_rightmost_leaf_after_build_and_reload() ! {
	tree, _, cfg := multi_leaf_fixture()!
	for current in [tree, reload_fixture(tree)!] {
		for key in ['k197', 'k198'] {
			if _ := current.append_sorted_bulk_with_timings([KVPair{ key: key.bytes() }], cfg) {
				assert false
			} else {
				assert err.msg().contains('greater than')
			}
		}
		assert current.root_node()!.max_key == 'k198'.bytes()
		next := current.append_sorted_bulk_with_timings([KVPair{ key: 'k199'.bytes() }], cfg)!.tree
		assert next.has('k198'.bytes())
		assert next.has('k199'.bytes())
	}
}

fn test_subtree_counts_survive_serialization() ! {
	tree, _, _ := multi_leaf_fixture()!
	assert tree.root_node()!.level > 1
	loaded := reload_fixture(tree)!
	assert loaded.root.item_count == 100
	mut store := MemoryNodeStore.new()
	store.put_tree(loaded)!
	for node in tree.nodes.values() {
		cid := node.cid
		assert loaded.nodes[cid].item_count == node.item_count
		assert Tree.total_count_in_byte_store(cid, mut store)! == node.item_count
	}
}
