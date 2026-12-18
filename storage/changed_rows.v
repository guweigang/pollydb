module storage

// collect_delta emits nodes in key order before Tree.delta sorts the CIDs.
// A shared leaf contributes exactly the same keys and values to both streams,
// even when a split moved it to another parent.
struct ChangedLeafCursor {
	tree Tree
	cids []string
mut:
	pos    int
	layout NodeLayout
	slot   int
}

fn changed_leaf_cursor(tree Tree, other Tree) !ChangedLeafCursor {
	mut cids := []string{}
	mut ignored := []string{}
	tree.collect_delta(tree.root.cid, other.nodes, mut cids, mut ignored, false)!
	return ChangedLeafCursor{ tree: tree, cids: cids }
}

fn (mut cursor ChangedLeafCursor) advance() !bool {
	for cursor.slot >= cursor.layout.item_count {
		if cursor.pos >= cursor.cids.len {
			return false
		}
		cid := cursor.cids[cursor.pos]
		cursor.pos++
		node := cursor.tree.nodes.get(cid) or { return error('missing diff node: ${cid}') }
		if node.kind == .internal { continue }
		cursor.layout = NodeLayout.from_bytes(node.data)!
		cursor.slot = 0
	}
	cursor.slot++
	return true
}

fn collect_changed_typed_rows_exact(specs []TypedTableSpec, base_tree Tree, resolved_tree Tree) !map[string]map[string][]u8 {
	mut changed := map[string]map[string][]u8{}
	if specs.len == 0 || base_tree.root.cid == resolved_tree.root.cid { return changed }
	mut prefixes := [][]u8{}
	for spec in specs {
		prefixes << encode_table_prefix(spec.table.storage_name())
	}
	mut left := changed_leaf_cursor(base_tree, resolved_tree)!
	mut right := changed_leaf_cursor(resolved_tree, base_tree)!
	mut a := left.advance()!
	mut b := right.advance()!
	for a || b {
		cmp := if !a {
			1
		} else if !b {
			-1
		} else {
			compare_key_bytes(left.layout.key_view(left.slot - 1), right.layout.key_view(right.slot - 1))
		}
		if cmp != 0 || left.layout.value_view(left.slot - 1) != right.layout.value_view(right.slot - 1) {
			key := if cmp <= 0 {
				left.layout.key_view(left.slot - 1)
			} else {
				right.layout.key_view(right.slot - 1)
			}
			for i, prefix in prefixes {
				if has_prefix_bytes(key, prefix) {
					pk := key[prefix.len..]
					changed[specs[i].table.name][pk.hex()] = pk.clone()
				}
			}
		}
		if cmp <= 0 { a = left.advance()! }
		if cmp >= 0 { b = right.advance()! }
	}
	return changed
}
