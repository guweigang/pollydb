module storage

// A valid leaf can prove absence. Traversal and decoding errors must
// propagate instead of being interpreted as an empty query result.
fn (layout NodeLayout) find_table_row(codec TypedRowCodec, key []u8, primary_key []u8, columns []string) !(TypedSchemaRow, bool) {
	pos := layout.bound_index(key, false)
	if pos == layout.item_count || layout.key_view(pos) != key {
		return TypedSchemaRow{}, false
	}
	projection := codec.table_projection(columns)!
	data := projection.decode(codec, layout.value_view(pos))!
	return TypedSchemaRow{ primary_key: primary_key.clone(), data: data }, true
}

pub fn (mut reader SnapshotTableReader) find_row(primary_key []u8, columns []string) !(TypedSchemaRow, bool) {
	if reader.root_cid == '' { return TypedSchemaRow{}, false }
	key := database_row_key_with_prefix(reader.row_prefix, primary_key)
	path, _ := Tree.byte_store_path_to_leaf(reader.root_cid.bytes(), key, mut reader.node_store)!
	return path.last().layout.find_table_row(reader.codec, key, primary_key, columns)
}

pub fn (view TypedSchemaView) find_row(primary_key []u8, columns []string) !(TypedSchemaRow, bool) {
	if view.table.tree.root.cid == '' { return TypedSchemaRow{}, false }
	key := view.table.key_for(primary_key)
	layout, _ := view.table.tree.lookup_leaf(key)!
	return layout.find_table_row(view.codec, key, primary_key, columns)
}
