module storage

// A snapshot owns a root bucket. CID digits distribute nodes across a radix
// tree independently of the ordering of the user's keys.
pub struct TreeNodeIndex {
	root NodeBucket
pub:
	len int
}

struct NodeBucket {
mut:
	branches []NodeBucket
	entries  []Node
}

const node_bucket_limit = 8

// CIDs are lowercase hexadecimal. Compare the entire CID at the leaf.
fn cid_slot(cid string, depth int) int {
	// Also tolerate noncanonical keys passed to get or a custom NodeStore.
	if depth >= cid.len {
		return 0
	}
	b := cid[depth]
	return match b {
		`0`...`9` { int(b - `0`) }
		`a`...`f` { int(b - `a`) + 10 }
		else { int(b & 15) }
	}
}

pub fn (index TreeNodeIndex) get(cid string) ?Node {
	mut bucket := index.root
	mut depth := 0
	for bucket.branches.len > 0 {
		bucket = bucket.branches[cid_slot(cid, depth)]
		depth++
	}
	for node in bucket.entries {
		if node.cid == cid {
			return node
		}
	}
	return none
}

pub fn (index TreeNodeIndex) contains(cid string) bool {
	_ := index.get(cid) or { return false }
	return true
}

pub fn (index TreeNodeIndex) [] (cid string) Node {
	return index.get(cid) or { Node{} }
}

pub fn (index TreeNodeIndex) values() []Node {
	mut nodes := []Node{cap: index.len}
	index.root.collect(mut nodes)
	return nodes
}

fn (bucket NodeBucket) collect(mut out []Node) {
	out << bucket.entries
	for child in bucket.branches {
		child.collect(mut out)
	}
}

// Builders starting from a snapshot copy only the branch arrays on the
// affected path. A fresh bulk builder owns its arrays and can write directly.
fn (mut bucket NodeBucket) insert(node Node, depth int, shared bool) int {
	if bucket.branches.len == 0 {
		for entry in bucket.entries {
			if entry.cid == node.cid {
				return 0
			}
		}
		if bucket.entries.len < node_bucket_limit || depth >= node.cid.len {
			if shared {
				mut copy := []Node{cap: bucket.entries.len + 1}
				copy << bucket.entries
				bucket.entries = copy
			}
			bucket.entries << node
			return 1
		}
		bucket.branches = []NodeBucket{len: 16}
		for entry in bucket.entries {
			bucket.branches[cid_slot(entry.cid, depth)].insert(entry, depth + 1, false)
		}
		bucket.entries = []
		return bucket.branches[cid_slot(node.cid, depth)].insert(node, depth + 1, false)
	}
	if shared {
		bucket.branches = bucket.branches.clone()
	}
	return bucket.branches[cid_slot(node.cid, depth)].insert(node, depth + 1, shared)
}

fn (mut bucket NodeBucket) remove(cid string, depth int) {
	if bucket.branches.len > 0 {
		bucket.branches = bucket.branches.clone()
		bucket.branches[cid_slot(cid, depth)].remove(cid, depth + 1)
		for child in bucket.branches {
			if child.entries.len > 0 || child.branches.len > 0 {
				return
			}
		}
		bucket.branches = []
		return
	}
	// Allocate a compact array so the old backing allocation cannot retain
	// a removed node's data, even when it was the last element.
	mut kept := []Node{cap: bucket.entries.len - 1}
	for node in bucket.entries {
		if node.cid != cid {
			kept << node
		}
	}
	bucket.entries = kept
}

fn (index TreeNodeIndex) without(cid string) TreeNodeIndex {
	mut root := index.root
	root.remove(cid, 0)
	return TreeNodeIndex{ len: index.len - 1, root: root }
}

fn (mut builder TreeBuilder) index_node(node Node) {
	mut root := builder.nodes.root
	added := root.insert(node, 0, builder.shared)
	builder.nodes = TreeNodeIndex{ len: builder.nodes.len + added, root: root }
}

fn (tree Tree) path_builder(path []TreePathStep, cfg ChunkConfig) TreeBuilder {
	mut nodes := tree.nodes
	for step in path {
		nodes = nodes.without(step.node.cid)
	}
	return TreeBuilder{ cfg: cfg, nodes: nodes, shared: true }
}

fn (builder TreeBuilder) resolve_node(cid string) !Node {
	if node := builder.nodes.get(cid) {
		return node
	}
	for source in builder.sources {
		if node := source.get(cid) {
			return node
		}
	}
	return error('missing tree node: ${cid}')
}

fn (index TreeNodeIndex) persist(mut store NodeStore, skip_existing bool) ! {
	index.root.persist(mut store, skip_existing)!
}

fn (bucket NodeBucket) persist(mut store NodeStore, skip_existing bool) ! {
	for node in bucket.entries {
		if !skip_existing || !store.has(node.cid) {
			store.put(node)!
		}
	}
	for child in bucket.branches {
		child.persist(mut store, skip_existing)!
	}
}
