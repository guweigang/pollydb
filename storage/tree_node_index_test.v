module storage

fn index_fixture() !(Tree, ChunkConfig) {
	cfg := ChunkConfig{ min_size: 80, max_size: 80 }
	mut items := []KVPair{}
	for i in 0 .. 100 {
		items << KVPair{ key: 'k${i * 2:03}'.bytes(), value: 'original'.bytes() }
	}
	return Tree.build_sorted_bulk(items, cfg)!, cfg
}

fn assert_exact_index(tree Tree) ! {
	expected := tree.reachable_cids()!
	mut actual := tree.nodes.values().map(it.cid)
	actual.sort()
	assert actual == expected
	assert tree.nodes.len == expected.len
	for cid in expected {
		assert tree.nodes[cid].cid == cid
	}
}

fn test_repeated_updates_release_old_paths_and_preserve_snapshots() ! {
	base, cfg := index_fixture()!
	key := 'k040'.bytes()
	old := base.get(key)!
	mut current := base
	mut snapshots := []Tree{}
	for i in 0 .. 200 {
		if i % 50 == 0 {
			snapshots << current
		}
		previous := current.root.cid
		current = current.put(KVPair{ key: key, value: 'v${i}'.bytes() }, cfg)!
		assert current.nodes.get(previous) == none
		assert_exact_index(current)!
	}
	assert base.get(key)! == old
	for i, snapshot in snapshots {
		assert_exact_index(snapshot)!
		if i > 0 {
			assert snapshot.get(key)!.value.bytestr() == 'v${i * 50 - 1}'
		}
	}
	mut store := MemoryNodeStore.new()
	store.put_tree(current)!
	assert store.nodes.len == current.nodes.len
	assert !store.has(base.root.cid)
	assert Tree.load(current.root.cid, mut store)!.items()! == current.items()!
}

fn test_incremental_updates_share_unaffected_index_buckets() ! {
	base, cfg := index_fixture()!
	next := base.put(KVPair{ key: 'k040'.bytes(), value: 'changed!'.bytes() }, cfg)!
	mut shared := 0
	for i, bucket in base.nodes.root.branches {
		if bucket.entries.len > 0 && bucket.entries.data == next.nodes.root.branches[i].entries.data {
			shared++
		}
	}
	assert shared > 0
	assert_exact_index(base)!
	assert_exact_index(next)!
}

fn test_index_prunes_deleted_leaves_and_rebuilt_append_levels() ! {
	base, cfg := index_fixture()!
	mut current := base
	for i in 0 .. 99 {
		current = current.delete('k${i * 2:03}'.bytes(), cfg)!
		assert_exact_index(current)!
	}
	assert current.leaf_refs()!.len == 1
	assert current.items()!.len == 1
	for i in 100 .. 125 {
		item := KVPair{ key: 'k${i * 2:03}'.bytes(), value: 'added'.bytes() }
		current = current.append_sorted_bulk_with_timings([item], cfg)!.tree
		assert_exact_index(current)!
	}
	assert current.items()!.len == 26
	assert base.items()!.len == 100
	assert_exact_index(base)!
}

fn test_index_prunes_intermediate_batch_and_merge_nodes() ! {
	base, cfg := index_fixture()!
	changes := [Mutation.put('k002'.bytes(), 'left'.bytes()),
		Mutation.put('k090'.bytes(), 'middle'.bytes())]
	ours := base.apply_mutations_no_duplicates(changes, cfg)!.tree
	theirs := base.apply_mutations([Mutation.put('k198'.bytes(), 'right'.bytes())], cfg)!.tree
	merged := three_way_merge(Commit{}, Commit{}, Commit{}, base, ours, theirs, cfg)!.tree
	for tree in [base, ours, theirs, merged] {
		assert_exact_index(tree)!
	}
	assert merged.get('k002'.bytes())!.value.bytestr() == 'left'
	assert merged.get('k198'.bytes())!.value.bytestr() == 'right'
}

fn test_sparse_batches_cross_separator_keys_and_skip_untouched_leaves() ! {
	base, cfg := index_fixture()!
	mut updates := []Mutation{}
	for i in [0, 2, 4, 6, 8, 80, 144, 198] {
		updates << Mutation.delete('k${i:03}'.bytes())
	}
	updates << Mutation.put('k081'.bytes(), 'gap'.bytes())
	pruned := base.apply_mutations_no_duplicates(updates, cfg)!.tree
	assert pruned.items()! == base.apply_mutations(updates, cfg)!.tree.items()!
	assert_exact_index(pruned)!
	mut inserts := []Mutation{}
	for i in [199, 9, 7, 1, 163, 161] {
		inserts << Mutation.put('k${i:03}'.bytes(), 'insert'.bytes())
	}
	inserted := base.apply_insert_mutations_no_existing(inserts, cfg) or { return error('expected inserts to succeed') }
	assert inserted.tree.items()! == base.apply_mutations(inserts, cfg)!.tree.items()!
	assert_exact_index(inserted.tree)!
	assert_exact_index(base)!
}

fn test_node_index_shared_prefix_split_does_not_change_original() {
	mut builder := TreeBuilder.new(ChunkConfig{})
	for i in 0 .. node_bucket_limit {
		builder.index_node(Node{ cid: 'aaaa${i}' })
	}
	before := builder.nodes
	mut next := TreeBuilder{ nodes: before, shared: true }
	next.index_node(Node{ cid: 'aaaa9' })
	assert before.len == node_bucket_limit
	assert before.get('aaaa9') == none
	assert next.nodes.len == node_bucket_limit + 1
	assert next.nodes['aaaa9'].cid == 'aaaa9'
	for i in 0 .. node_bucket_limit {
		assert next.nodes['aaaa${i}'].cid == before['aaaa${i}'].cid
	}
}

fn assert_tree_levels(tree Tree) ! {
	assert_exact_index(tree)!
	for node in tree.nodes.values() {
		if node.kind == .leaf {
			assert node.level == 0
			continue
		}
		children := node.child_refs()!
		assert children.len > 0
		if node.cid == tree.root.cid {
			assert children.len >= 2
		}
		for child in children {
			assert tree.nodes[child.cid].level == node.level - 1
		}
	}
}

fn test_deleting_one_leaf_preserves_non_root_levels() ! {
	base, cfg := index_fixture()!
	mut deletes := []Mutation{}
	for i in 0 .. 4 {
		deletes << Mutation.delete('k${i * 2:03}'.bytes())
	}
	for updated in [base.apply_mutations(deletes, cfg)!.tree,
		base.apply_mutations_no_duplicates(deletes, cfg)!.tree] {
		assert_tree_levels(updated)!
		assert updated.items()! == base.items()![4..]
		assert updated.root.item_count == 96
	}
	assert_tree_levels(base)!
}

fn test_deleting_to_one_record_contracts_all_root_levels() ! {
	base, cfg := index_fixture()!
	mut current := base
	for i in 0 .. 99 {
		current = current.delete('k${i * 2:03}'.bytes(), cfg)!
	}
	expected := Tree.build([base.get('k198'.bytes())!], cfg)!
	assert current.root == expected.root
	assert current.nodes.len == 1
	assert_tree_levels(current)!
	assert base.items()!.len == 100
	assert_tree_levels(base)!
}

fn test_rewrite_contracts_legacy_root_chain_without_changing_snapshot() ! {
	_, cfg := index_fixture()!
	mut builder := TreeBuilder.new(cfg)
	mut refs := builder.build_leaf_level([KVPair{ key: 'key'.bytes(), value: 'old'.bytes() }])!
	for level in 1 .. 4 {
		refs = builder.build_internal_level(level, refs)!
	}
	legacy := Tree{ root: refs[0], nodes: builder.nodes }
	mut store := MemoryNodeStore.new()
	store.put_tree(legacy)!
	loaded := Tree.load(legacy.root.cid, mut store)!
	assert loaded.root == legacy.root
	item := KVPair{ key: 'key'.bytes(), value: 'new'.bytes() }
	next := loaded.put(item, cfg)!
	assert next.root == Tree.build([item], cfg)!.root
	assert_tree_levels(next)!
	assert loaded.nodes.len == 4
	assert loaded.get(item.key)!.value == 'old'.bytes()
}

fn test_merge_preserves_single_child_below_root() ! {
	base, cfg := index_fixture()!
	mut ours := base
	for i in 0 .. 4 {
		ours = ours.delete('k${i * 2:03}'.bytes(), cfg)!
	}
	theirs := base.put(KVPair{ key: 'k008'.bytes(), value: 'modified'.bytes() }, cfg)!
	merged := three_way_merge(Commit{}, Commit{}, Commit{}, base, ours, theirs, cfg)!.tree
	assert_tree_levels(merged)!
	assert merged.items()! == theirs.items()![4..]
}

fn test_merge_after_one_branch_contracts_to_a_shorter_internal_root() ! {
	base, cfg := index_fixture()!
	mut ours := base
	for i in 0 .. 64 {
		ours = ours.delete('k${i * 2:03}'.bytes(), cfg)!
		assert_tree_levels(ours)!
	}
	assert ours.root_node()!.level > 0
	assert ours.root_node()!.level < base.root_node()!.level
	theirs := base.put(KVPair{ key: 'k198'.bytes(), value: 'modified'.bytes() }, cfg)!
	merged := three_way_merge(Commit{}, Commit{}, Commit{}, base, ours, theirs, cfg)!.tree
	assert_tree_levels(merged)!
	assert merged.items()! == theirs.items()![64..]
}
