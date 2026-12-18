module storage

struct TreeChunkPolicy {
	min_size int
	max_size int
	mask     u64
}

fn (cfg ChunkConfig) tree_policy() TreeChunkPolicy {
	return TreeChunkPolicy{cfg.min_size, cfg.max_size, cfg.mask}
}

fn (tree Tree) matches_policy(cfg ChunkConfig) bool {
	return tree.policy.min_size > 0 && tree.policy == cfg.tree_policy()
}

fn check_sorted_keys(items []KVPair) ! {
	for i in 1 .. items.len {
		if compare_key_bytes(items[i - 1].key, items[i].key) >= 0 {
			return error('expected strictly increasing keys at index ${i}')
		}
	}
}

struct NodeEdit {
	old  NodeRef
	refs []NodeRef
}

// The first key of the nearest right sibling is the exclusive end of this
// subtree. A non-first child can never start with the empty byte string.
fn subtree_end(path []TreePathStep, depth int) []u8 {
	for i := depth - 1; i >= 0; i-- {
		step := path[i]
		if step.selected_idx + 1 < step.child_refs.len {
			return step.child_refs[step.selected_idx + 1].key
		}
	}
	return []u8{}
}

// A partial group can be emitted only at the end of the entire level.
// Otherwise carry it into the next old node, until two cut points coincide.
fn take_closed_groups(mut groups []ChunkGroup, upper []u8) int {
	if upper.len > 0 && groups.len > 0 && !groups.last().closed {
		return groups.pop().start
	}
	return -1
}

fn merge_leaf_edits(items []KVPair, changes []Mutation, insert_only bool) ![]KVPair {
	if insert_only {
		return apply_sorted_insert_mutations_to_leaf_items(items, changes) or {
			return error('insert would replace an existing key')
		}
	}
	return apply_sorted_mutations_to_leaf_items(items, changes)
}

fn (tree Tree) edit_sorted(sorted []Mutation, cfg ChunkConfig, insert_only bool) !Tree {
	if sorted.len == 0 {
		return tree
	}
	cfg.validate()!
	for i, change in sorted {
		if i > 0 && compare_key_bytes(sorted[i - 1].key, change.key) >= 0 {
			return error('expected unique sorted mutations')
		}
		if change.op == .delete && (insert_only || tree.root.cid == '') {
			return error('cannot delete from an empty tree or insert-only batch')
		}
	}
	if !tree.matches_policy(cfg) {
		// Legacy snapshots and changes of configuration may have arbitrary
		// boundaries. Re-establish the invariant once on the first write.
		items := merge_leaf_edits(tree.items()!, sorted, insert_only)!
		if items.len == 0 {
			return error('deleting the last key would produce an empty tree')
		}
		return Tree.build_sorted(items, cfg)
	}
	mut builder := TreeBuilder{ cfg: cfg, nodes: tree.nodes, shared: true }
	first := tree.path_to_leaf(sorted[0].key)!
	mut edits := tree.edit_leaves(first, sorted, insert_only, mut builder)!
	for depth := first.len - 2; depth >= 0; depth-- {
		edits = tree.edit_parents(first, depth, edits, mut builder)!
	}
	return builder.finish_levels(edits[0].refs, first.len)
}

fn (tree Tree) edit_leaves(first []TreePathStep, sorted []Mutation, insert_only bool, mut builder TreeBuilder) ![]NodeEdit {
	mut edits := []NodeEdit{}
	mut offset := 0
	mut carry := []KVPair{}
	mut path := first.clone()
	mut state := TreeChunkState{}
	for {
		node := path.last().node
		upper := subtree_end(path, path.len - 1)
		start := offset
		for offset < sorted.len && (upper.len == 0 || compare_key_bytes(sorted[offset].key, upper) < 0) {
			offset++
		}
		consumed := carry.len
		items := node.leaf_items()!
		if offset > start {
			carry << merge_leaf_edits(items, sorted[start..offset], insert_only)!
		} else {
			carry << items
		}
		mut groups := state.leaf_groups(carry, consumed, builder.cfg)
		tail := take_closed_groups(mut groups, upper)
		builder.nodes = builder.nodes.without(node.cid)
		result := builder.build_leaf_groups(carry, groups, 0)!
		edits << NodeEdit{ old: node.to_ref(), refs: result.refs }
		if tail >= 0 {
			carry = carry[tail..].clone()
			path = tree.next_leaf_path(path)!
		} else if offset < sorted.len {
			carry = []
			path = tree.path_to_leaf(sorted[offset].key)!
		} else {
			break
		}
	}
	return edits
}

// Every edit replaces one old child with zero or more new children. Consume
// all edits to a parent before rechunking it, including edits from splits
// and from records carried over an old parent boundary.
fn (tree Tree) edit_parents(first []TreePathStep, depth int, changes []NodeEdit, mut builder TreeBuilder) ![]NodeEdit {
	mut edits := []NodeEdit{}
	mut offset := 0
	mut carry := []NodeRef{}
	mut seek := changes[0].old.key.clone()
	for {
		path := if edits.len == 0 { first } else { tree.path_to_leaf(seek)! }
		step := path[depth]
		upper := subtree_end(path, depth)
		for child in step.child_refs {
			if offset < changes.len && changes[offset].old.cid == child.cid {
				carry << changes[offset].refs
				offset++
			} else {
				carry << child
			}
		}
		if offset < changes.len && (upper.len == 0 || compare_key_bytes(changes[offset].old.key, upper) < 0) {
			return error('unmatched child during tree update')
		}
		mut groups := builder.cfg.chunk_children(carry)!
		tail := take_closed_groups(mut groups, upper)
		builder.nodes = builder.nodes.without(step.node.cid)
		refs := builder.build_internal_groups(step.node.level, carry, groups)!
		edits << NodeEdit{ old: step.node.to_ref(), refs: refs }
		if tail >= 0 {
			carry = carry[tail..].clone()
			seek = upper.clone()
		} else if offset < changes.len {
			carry = []
			seek = changes[offset].old.key.clone()
		} else {
			break
		}
	}
	return edits
}

fn (mut builder TreeBuilder) finish_levels(initial []NodeRef, start_level int) !Tree {
	if initial.len == 0 {
		return error('deleting the last key would produce an empty tree')
	}
	mut refs := initial.clone()
	mut level := start_level
	for refs.len > 1 {
		refs = builder.build_internal_level(level, refs)!
		level++
	}
	return builder.normalize_root(refs[0])
}
