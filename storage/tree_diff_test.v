module storage

fn diff_fixture(n int) !Tree {
	mut pairs := []KVPair{}
	for i in 0 .. n {
		pairs << KVPair{ key: 'k${i:04}'.bytes(), value: 'before'.bytes() }
	}
	return Tree.build(pairs, ChunkConfig{ min_size: 100, max_size: 100 })
}

fn assert_merkle_delta(a Tree, b Tree) ! {
	mut left := map[string]bool{}
	mut right := map[string]bool{}
	if a.root.cid != '' {
		for cid in a.reachable_cids()! { left[cid] = true }
	}
	if b.root.cid != '' {
		for cid in b.reachable_cids()! { right[cid] = true }
	}
	mut added := right.keys().filter(it !in left)
	mut removed := left.keys().filter(it !in right)
	mut reused := left.keys().filter(it in right)
	added.sort()
	removed.sort()
	reused.sort()
	full := a.diff(b)
	assert full.added_cids == added
	assert full.removed_cids == removed
	assert full.reused_cids == reused
	assert !full.reused_subtrees_only
	delta := a.delta(b)
	assert delta.reused_subtrees_only
	assert delta.added_cids == added
	assert delta.removed_cids == removed
	mut expanded := map[string]bool{}
	for cid in delta.reused_cids {
		assert cid !in expanded
		a.collect_reachable_cids(a.nodes[cid], mut expanded)!
	}
	mut actual := expanded.keys()
	actual.sort()
	assert actual == reused
}

fn test_merkle_delta_handles_empty_snapshots_and_regrouping() ! {
	base := diff_fixture(400)!
	smaller := diff_fixture(100)!
	for other in [Tree{}, base, smaller,
		Tree.build(base.items()!, ChunkConfig{ min_size: 190, max_size: 190 })!] {
		assert_merkle_delta(base, other)!
		assert_merkle_delta(other, base)!
	}
	assert_merkle_delta(Tree{}, Tree{})!
	assert base.delta(base).reused_cids == [base.root.cid]
}

fn test_write_diff_skips_shared_descendants() ! {
	base := diff_fixture(1000)!
	cfg := ChunkConfig{ min_size: 100, max_size: 100 }
	update := base.apply_mutations([Mutation.put('k0500'.bytes(), 'after!'.bytes())], cfg)!
	assert_merkle_delta(base, update.tree)!
	assert update.diff == base.delta(update.tree)
	assert update.diff.reused_cids.len < base.nodes.len / 4
	assert update.diff.removed_cids.len == base.root_node()!.level + 1
	assert update.diff.added_cids.len == update.diff.removed_cids.len
	disabled := base.diff_for_write(update.tree, ChunkConfig{ enable_write_diff: false })
	assert disabled.added_cids.len == 0
	assert disabled.removed_cids.len == 0
	assert disabled.reused_cids.len == 0
}
