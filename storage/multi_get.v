module storage

struct LookupKey {
	key []u8
	pos int
}

// Walk the union of lookup paths once. Results own their bytes even when
// several input positions refer to the same key.
pub fn Tree.multi_get_in_byte_store(root_cid string, keys [][]u8, mut store NodeByteStore) ![]KVPair {
	if keys.len == 0 { return []KVPair{} }
	if keys.len == 1 { return [Tree.lookup_in_byte_store(root_cid, keys[0], mut store)!] }
	mut order := []LookupKey{cap: keys.len}
	mut sorted := true
	for i, key in keys {
		if i > 0 && compare_key_bytes(keys[i - 1], key) > 0 { sorted = false }
		order << LookupKey{key, i}
	}
	if !sorted {
		order.sort_with_compare(fn (a &LookupKey, b &LookupKey) int {
			return compare_key_bytes(a.key, b.key)
		})
	}
	mut out := []KVPair{len: keys.len}
	multi_get_node(root_cid.bytes(), order, mut store, mut out)!
	return out
}

fn multi_get_node(cid []u8, keys []LookupKey, mut store NodeByteStore, mut out []KVPair) ! {
	layout := read_node_layout(cid, mut store)!
	// Density is local to each node. A large batch at the root may split
	// into single probes in wide leaves. Keep the merge scan for dense runs.
	sparse := keys.len <= layout.item_count / 16
	mut idx := 0
	if layout.kind == .leaf {
		if sparse {
			for k in keys {
				out[k.pos] = layout.find_leaf_item(k.key)!
			}
			return
		}
		for k in keys {
			for idx < layout.item_count && compare_key_bytes(layout.key_view(idx), k.key) < 0 {
				idx++
			}
			if idx == layout.item_count || compare_key_bytes(layout.key_view(idx), k.key) != 0 {
				return error('key not found: ${k.key.bytestr()}')
			}
			out[k.pos] = KVPair{ key: k.key.clone(), value: layout.value_view(idx).clone() }
		}
		return
	}
	if layout.item_count == 0 { return error('internal node has no children: ${cid.bytestr()}') }
	mut start := 0
	for start < keys.len {
		if sparse {
			idx = layout.choose_child_index_for_key(keys[start].key)
		} else {
			for idx + 1 < layout.item_count && compare_key_bytes(layout.key_view(idx + 1), keys[start].key) <= 0 {
				idx++
			}
		}
		mut end := start + 1
		if idx + 1 == layout.item_count {
			end = keys.len
		} else {
			bound := layout.key_view(idx + 1)
			for end < keys.len && compare_key_bytes(keys[end].key, bound) < 0 { end++ }
		}
		multi_get_node(layout.child_cid_view(idx)!, keys[start..end], mut store, mut out)!
		start = end
	}
}

fn read_primary_rows(root string, prefix []u8, codec TypedRowCodec, primary_keys [][]u8, columns []string, mut store NodeByteStore) ![]TypedSchemaRow {
	mut keys := [][]u8{cap: primary_keys.len}
	for pk in primary_keys { keys << database_row_key_with_prefix(prefix, pk) }
	items := Tree.multi_get_in_byte_store(root, keys, mut store)!
	mut rows := []TypedSchemaRow{cap: items.len}
	for i, item in items {
		rows << TypedSchemaRow{ primary_key: primary_keys[i].clone(), data: codec.decode_projected(item.value, columns)! }
	}
	return rows
}

fn (mut reader BranchIndexReader) rows_from_index_items(items []KVPair, columns []string, exact_len int) ![]TypedSchemaRow {
	rows, _ := reader.rows_from_index_items_counted(items, columns, exact_len)!
	return rows
}

fn (mut reader BranchIndexReader) rows_from_index_items_counted(items []KVPair, columns []string, exact_len int) !([]TypedSchemaRow, int) {
	tuple := reader.index.composite_projection(reader.codec.table, columns)
	key_only := reader.index.key_covers_columns(reader.index_column, columns)
	can_cover := if columns.len == 0 {
		reader.index.stores_full_row()
	} else {
		reader.index.can_cover_columns(columns)
	}
	mut rows := []TypedSchemaRow{len: items.len}
	mut keys := [][]u8{}
	mut positions := []int{}
	for i, item in items {
		suffix := item.key[reader.index_prefix.len..]
		separator := index_separator(suffix, reader.index_column, exact_len)!
		key := suffix[separator + 1..]
		if key_only {
			mut data := TypedRowData.new()
			decode_index_column(mut data, reader.index_column, suffix[..separator])!
			rows[i] = TypedSchemaRow{ primary_key: key.clone(), data: data }
		} else if tuple.available(item.value) {
			data := tuple.decode(reader.codec, suffix[..separator], item.value)!
			rows[i] = TypedSchemaRow{ primary_key: key.clone(), data: data }
		} else if can_cover && item.value.len > 0 {
			rows[i] = TypedSchemaRow{ primary_key: key.clone(), data: reader.codec.decode_index_projection(reader.index, suffix[..separator], item.value, columns)! }
		} else {
			keys << key
			positions << i
		}
	}
	if keys.len > 0 {
		base := read_primary_rows(reader.row_root_cid, reader.row_prefix, reader.codec, keys, columns, mut reader.node_store)!
		for i, row in base { rows[positions[i]] = row }
	}
	return rows, keys.len
}
