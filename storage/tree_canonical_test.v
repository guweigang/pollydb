module storage

fn canonical_pairs(n int) []KVPair {
	mut items := []KVPair{}
	for i in 0 .. n {
		items << KVPair{ key: '${i * 2:05}'.bytes(), value: 'r${i}'.repeat(1 + (i * 7) % 13).bytes() }
	}
	return items
}

fn assert_canonical(tree Tree, expected []KVPair, cfg ChunkConfig) ! {
	reference := Tree.build(expected, cfg)!
	assert tree.root == reference.root
	assert tree.items()! == reference.items()!
	assert tree.nodes.len == tree.reachable_node_count()!
	assert tree.reachable_cids()! == reference.reachable_cids()!
}

fn test_bulk_append_and_incremental_build_are_history_independent() ! {
	items := canonical_pairs(241)
	for cfg in [ChunkConfig{ min_size: 90, max_size: 280, mask: 31 },
		ChunkConfig{ min_size: 64, max_size: 64 }, ChunkConfig{}] {
		assert_canonical(Tree.build_sorted_bulk(items, cfg)!, items, cfg)!
		mut tree := Tree.build(items[..1], cfg)!
		for i := 1; i < items.len; i += 17 {
			end := if i + 17 < items.len { i + 17 } else { items.len }
			tree = tree.append_sorted_bulk_with_timings(items[i..end], cfg)!.tree
			assert_canonical(tree, items[..end], cfg)!
		}
		mut reverse := Tree.build([items.last()], cfg)!
		for i := items.len - 2; i >= 0; i-- {
			reverse = reverse.put(items[i], cfg)!
		}
		assert_canonical(reverse, items, cfg)!
	}
}

fn test_sparse_edits_resynchronize_and_reverse_exactly() ! {
	items := canonical_pairs(360)
	cfg := ChunkConfig{ min_size: 80, max_size: 350, mask: 63 }
	base := Tree.build(items, cfg)!
	mut edits := []Mutation{}
	mut expected := []KVPair{}
	mut undo := []Mutation{}
	for i, row in items {
		if i % 13 == 0 {
			edits << Mutation.delete(row.key)
			undo << Mutation.put(row.key, row.value)
		} else if i % 17 == 0 {
			value := 'large'.repeat(i + 1).bytes()
			edits << Mutation.put(row.key, value)
			undo << Mutation.put(row.key, row.value)
			expected << KVPair{ key: row.key, value: value }
		} else {
			expected << row
		}
		if i % 19 == 0 {
			key := '${i * 2 + 1:05}'.bytes()
			edits << Mutation.put(key, [u8(i)])
			expected << KVPair{ key: key, value: [u8(i)] }
			undo << Mutation.delete(key)
		}
	}
	edits.reverse_in_place()
	updated := base.apply_mutations_no_duplicates(edits, cfg)!.tree
	assert_canonical(updated, expected, cfg)!
	assert_canonical(base.apply_mutations(edits, cfg)!.tree, expected, cfg)!
	assert_canonical(updated.apply_mutations(undo, cfg)!.tree, items, cfg)!
	assert_canonical(base, items, cfg)!
}

fn test_reloaded_tree_and_policy_change_rebuild_canonical_boundaries() ! {
	items := canonical_pairs(300)
	cfg := ChunkConfig{ min_size: 45, max_size: 170, mask: 15 }
	base := Tree.build(items, cfg)!
	mut store := MemoryNodeStore.new()
	store.put_tree(base)!
	loaded := Tree.load(base.root.cid, mut store)!
	for policy in [cfg, ChunkConfig{}] {
		updated := loaded.delete(items[11].key, policy)!
		mut expected := items.clone()
		expected.delete(11)
		assert_canonical(updated, expected, policy)!
	}
	assert loaded.root == base.root
}

fn test_cdc_merge_across_shifted_boundaries_and_conflicts() ! {
	cfg := ChunkConfig{ min_size: 85, max_size: 240, mask: 63 }
	items := canonical_pairs(400)
	base := Tree.build(items, cfg)!
	mut left := []Mutation{}
	mut right := []Mutation{}
	mut expected := []KVPair{}
	for i, row in items {
		if i % 13 == 0 {
			left << Mutation.delete(row.key)
		} else if i % 11 == 0 {
			value := 'replace'.repeat(41).bytes()
			right << Mutation.put(row.key, value)
			expected << KVPair{ key: row.key, value: value }
		} else {
			expected << row
		}
		if i % 17 == 0 {
			key := '${i * 2 + 1:05}'.bytes()
			left << Mutation.put(key, [u8(i)])
			expected << KVPair{ key: key, value: [u8(i)] }
		}
	}
	ours := base.apply_mutations(left, cfg)!.tree
	theirs := base.apply_mutations(right, cfg)!.tree
	for result in [
		three_way_merge(Commit{}, Commit{}, Commit{}, base, ours, theirs, cfg)!,
		three_way_merge(Commit{}, Commit{}, Commit{}, base, theirs, ours, cfg)!,
	] {
		assert result.conflicts.len == 0
		assert result.changed_keys.len == left.len + right.len
		assert_canonical(result.tree, expected, cfg)!
	}
	conflicting := theirs.put(KVPair{ key: items[13].key, value: 'conflict'.bytes() }, cfg)!
	result := three_way_merge(Commit{}, Commit{}, Commit{}, base, ours, conflicting, cfg)!
	assert result.conflicts.len == 1
	assert result.conflicts[0].key == items[13].key
}

fn test_compatible_reload_keeps_incremental_path_and_append_checks_order() ! {
	cfg := ChunkConfig{ min_size: 128, max_size: 400, mask: 63 }
	items := canonical_pairs(550)
	tree := Tree.build(items[..500], cfg)!
	mut store := MemoryNodeStore.new()
	store.put_tree(tree)!
	loaded := Tree.load_with_config(tree.root.cid, cfg, mut store)!
	assert loaded.matches_policy(cfg)
	assert loaded.matches_policy(cfg.with_write_diff(false))
	assert !loaded.matches_policy(ChunkConfig{})
	appended := loaded.append_sorted_bulk_with_timings(items[500..], cfg)!.tree
	assert_canonical(appended, items, cfg)!
	delta := loaded.delta(appended)
	assert delta.removed_cids.len <= loaded.root_node()!.level + 1
	for bad in [[items[500], items[500]], [items[501], items[500]]] {
		if _ := loaded.append_sorted_bulk_with_timings(bad, cfg) {
			assert false
		} else {
			assert err.msg().contains('strictly increasing')
		}
	}
}

fn test_mixed_mutation_history_matches_reference_at_every_step() ! {
	mut rows := canonical_pairs(95)
	cfg := ChunkConfig{ min_size: 81, max_size: 179, mask: 31 }
	mut tree := Tree.build(rows, cfg)!
	for i in 0 .. 140 {
		slot := (i * 71 + 13) % rows.len
		if i % 4 == 0 {
			tree = tree.delete(rows[slot].key, cfg)!
			rows.delete(slot)
		} else {
			item := KVPair{ key: rows[slot].key, value: '${i}'.repeat((i * 31) % 90).bytes() }
			tree = tree.put(item, cfg)!
			rows[slot] = item
		}
		assert_canonical(tree, rows, cfg)!
	}
}

fn test_typed_bulk_append_and_interleaved_insert_match_sorted_build() ! {
	cfg := ChunkConfig{ min_size: 90, max_size: 256, mask: 31 }
	def := TableDef.new('users', [ColumnDef.new('id', .i64_, false)!], ['id'])!
	codec := TypedRowCodec.new(def)
	table := TableView.new(Tree{}, 'users')
	mut view := TypedIndexedSchemaView.new(TypedSchemaView.new(table, codec), [])!
	mut expected := []KVPair{}
	for phase in [0, 2, 1] {
		mut ops := []TypedWriteOp{}
		for j in 0 .. 160 {
			i := if phase == 2 { 320 + j } else { 2 * j + phase }
			key := '${i:04}'.bytes()
			mut row := TypedRowData.new()
			row.set('id', i64(i))
			ops << TypedWriteOp{ table_name: 'users', primary_key: key, row: row }
			expected << KVPair{ key: table.key_for(key), value: codec.encode(row)! }
		}
		view = view.apply_write_ops(ops, cfg)!.view
		assert_canonical(view.schema.table.tree, expected, cfg)!
	}
}

fn test_shifted_leaf_boundaries_across_parents_and_sparse_seeks() ! {
	// Fixed size cuts force a one-record shift across many consecutive leaves.
	cfg := ChunkConfig{ min_size: 256, max_size: 256 }
	mut items := []KVPair{}
	for i in 0 .. 600 {
		items << KVPair{ key: '${i:05}'.bytes(), value: 'v'.repeat(51).bytes() }
	}
	base := Tree.build(items, cfg)!
	assert base.root_node()!.level >= 2
	edits := [Mutation.delete(items[0].key), Mutation.put('00161a'.bytes(), items[0].value),
		Mutation.put(items[403].key, 'z'.repeat(51).bytes()), Mutation.delete(items[527].key)]
	mut expected := items.clone()
	expected.delete(527)
	expected[403] = KVPair{ key: items[403].key, value: edits[2].value }
	expected.insert(162, KVPair{ key: edits[1].key, value: edits[1].value })
	expected.delete(0)
	assert_canonical(base.apply_mutations_no_duplicates(edits, cfg)!.tree, expected, cfg)!
	assert_canonical(base, items, cfg)!
}

fn test_open_leaf_hash_resumes_at_every_record_boundary() ! {
	items := canonical_pairs(128)
	cfg := ChunkConfig{ min_size: 80, max_size: 100000, mask: 127 }
	expected := cfg.chunk_kvpair_stream(items)!
	assert expected.len > 1
	for split in 1 .. items.len {
		mut state := TreeChunkState{}
		mut groups := state.leaf_groups(items[..split], 0, cfg)
		tail := take_closed_groups(mut groups, [u8(1)])
		start := if tail < 0 { split } else { tail }
		for group in state.leaf_groups(items[start..], split - start, cfg) {
			groups << ChunkGroup{ closed: group.closed, start: group.start + start, end: group.end + start }
		}
		assert groups == expected
	}
}
