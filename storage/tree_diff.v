module storage

// Each snapshot index contains exactly its reachable nodes. Membership in
// the opposite index proves that the entire subtree is shared, even if a
// split or a root contraction moved it to a different parent.
fn (tree Tree) collect_delta(cid string, other TreeNodeIndex, mut exclusive []string, mut shared []string, report_shared bool) ! {
	if cid.len == 0 {
		return
	}
	if other.contains(cid) {
		if report_shared {
			shared << cid
		}
		return
	}
	node := tree.nodes.get(cid) or { return error('missing diff node: ${cid}') }
	exclusive << cid
	if node.kind == .internal {
		layout := NodeLayout.from_bytes(node.data)!
		for idx in 0 .. layout.item_count {
			tree.collect_delta(layout.child_cid_view(idx)!.bytestr(), other, mut exclusive, mut shared, report_shared)!
		}
	}
}

// delta reports all added and removed CIDs. Each reused CID stands for a
// maximal shared subtree. Identical trees require only a root comparison.
pub fn (tree Tree) delta(next Tree) TreeDiff {
	if tree.root.cid == next.root.cid {
		return TreeDiff{
			old_root_cid:         tree.root.cid
			new_root_cid:         next.root.cid
			reused_cids:          if tree.root.cid.len == 0 { []string{} } else { [tree.root.cid] }
			reused_subtrees_only: true
		}
	}
	mut added := []string{}
	mut removed := []string{}
	mut reused := []string{}
	tree.collect_delta(tree.root.cid, next.nodes, mut removed, mut reused, true) or { return tree.diff(next) }
	next.collect_delta(next.root.cid, tree.nodes, mut added, mut reused, false) or { return tree.diff(next) }
	added.sort()
	removed.sort()
	reused.sort()
	return TreeDiff{
		old_root_cid:         tree.root.cid
		new_root_cid:         next.root.cid
		added_cids:           added
		removed_cids:         removed
		reused_cids:          reused
		reused_subtrees_only: true
	}
}

fn (bucket NodeBucket) classify_cids(other TreeNodeIndex, mut exclusive []string, mut shared []string, report_shared bool) {
	for node in bucket.entries {
		if !other.contains(node.cid) {
			exclusive << node.cid
		} else if report_shared {
			shared << node.cid
		}
	}
	for child in bucket.branches {
		child.classify_cids(other, mut exclusive, mut shared, report_shared)
	}
}

// diff preserves the full sorted intersection for callers that measure
// reuse. Iterate the indexes directly without decoding nodes or building sets.
pub fn (tree Tree) diff(next Tree) TreeDiff {
	mut added := []string{}
	mut removed := []string{}
	mut reused := []string{}
	tree.nodes.root.classify_cids(next.nodes, mut removed, mut reused, true)
	next.nodes.root.classify_cids(tree.nodes, mut added, mut reused, false)
	added.sort()
	removed.sort()
	reused.sort()
	return TreeDiff{
		old_root_cid: tree.root.cid
		new_root_cid: next.root.cid
		added_cids:   added
		removed_cids: removed
		reused_cids:  reused
	}
}
