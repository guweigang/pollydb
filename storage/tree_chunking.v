module storage

// A cut is honored at the end of a record. Once it is known, the remaining
// bytes cannot affect this boundary or the next chunk's fresh hash.
struct TreeChunkState {
mut:
	hash u64
	size int
}

@[inline]
fn (state TreeChunkState) cut(cfg ChunkConfig) bool {
	return state.size >= cfg.min_size && (state.size >= cfg.max_size || (state.hash & cfg.mask) == 0)
}

fn (mut state TreeChunkState) feed(data []u8, cfg ChunkConfig) bool {
	// Before min_size there can be no cut. Each Gear step shifts one
	// bit left, so only the final 64 bytes can affect the first check.
	mut start := 0
	if data.len >= 64 && cfg.min_size - state.size > 64 {
		remaining := cfg.min_size - state.size
		start = if data.len < remaining { data.len - 64 } else { remaining - 64 }
		state.size += start
	}
	for i in start .. data.len {
		b := data[i]
		state.hash = rolling_hash(state.hash, b)
		state.size++
		if state.cut(cfg) {
			return true
		}
	}
	return false
}

fn (mut state TreeChunkState) leaf(key []u8, value []u8, cfg ChunkConfig) bool {
	state.hash = rolling_hash_u32(state.hash, u32(key.len))
	state.size += 4
	if state.cut(cfg) {
		return true
	}
	state.hash = rolling_hash_u32(state.hash, u32(value.len))
	state.size += 4
	return state.cut(cfg) || state.feed(key, cfg) || state.feed(value, cfg)
}

fn (mut state TreeChunkState) child(record []u8, first bool, cfg ChunkConfig) bool {
	// Every closed internal group must reduce fanout. Keep hashing the
	// first record without cutting instead of falling back to pairs globally.
	if first {
		for b in record {
			state.hash = rolling_hash(state.hash, b)
		}
		state.size += record.len
		return false
	}
	return state.feed(record, cfg)
}

fn (cfg ChunkConfig) chunk_kvpair_stream(items []KVPair) ![]ChunkGroup {
	cfg.validate()!
	mut state := TreeChunkState{}
	return state.leaf_groups(items, 0, cfg)
}

// items[..consumed] is the previous open group. It contributes to the
// first output group but has already been fed into this hash and size.
fn (mut state TreeChunkState) leaf_groups(items []KVPair, consumed int, cfg ChunkConfig) []ChunkGroup {
	mut groups := []ChunkGroup{}
	mut start := 0
	for i in consumed .. items.len {
		if state.leaf(items[i].key, items[i].value, cfg) {
			groups << ChunkGroup{ closed: true, start: start, end: i + 1 }
			start = i + 1
			state.hash = 0
			state.size = 0
		}
	}
	if start < items.len {
		groups << ChunkGroup{ start: start, end: items.len }
	}
	return groups
}

fn (cfg ChunkConfig) chunk_children(children []NodeRef) ![]ChunkGroup {
	cfg.validate()!
	mut groups := []ChunkGroup{}
	mut state := TreeChunkState{}
	mut start := 0
	for i, child in children {
		if state.child(child.record_bytes(), i == start, cfg) {
			groups << ChunkGroup{ closed: true, start: start, end: i + 1 }
			start = i + 1
			state = TreeChunkState{}
		}
	}
	if start < children.len {
		groups << ChunkGroup{ start: start, end: children.len }
	}
	return groups
}

// Only the final node at each level can end without a natural cut.
fn (cfg ChunkConfig) matches_chunk(node Node, rightmost bool) !bool {
	layout := NodeLayout.from_bytes(node.data)!
	mut state := TreeChunkState{}
	for i in 0 .. layout.item_count {
		cut := if node.kind == .leaf {
			state.leaf(layout.key_view(i), layout.value_view(i), cfg)
		} else {
			state.child(layout.value_view(i), i == 0, cfg)
		}
		if cut {
			return i + 1 == layout.item_count
		}
	}
	return rightmost
}
