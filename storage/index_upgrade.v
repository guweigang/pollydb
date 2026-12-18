module storage

import os

fn legacy_prefix(table string, index string) []u8 {
	return '${legacy_index_scope}${table}|${index}|'.bytes()
}

fn has_legacy_entries(root string, prefix []u8, mut store NodeByteStore) !bool {
	if root == '' { return false }
	mut cursor := ByteStorePrefixCursor.new(root, prefix, 1, mut store)!
	_, found := cursor.next(mut store)!
	return found
}

fn legacy_in_tree(tree Tree, prefix []u8) !bool {
	mut store := TransactionRangeStore{ nodes: tree.nodes }
	return has_legacy_entries(tree.root.cid, prefix, mut store)
}

fn index_source_dir(mut store NodeStore) string {
	if mut store is PersistentNodeStore {
		return os.dir(os.dir(store.chunks.path))
	}
	return ''
}

// V1 may already have overwritten a colliding entry. Neither the first nor
// last separator can recover it. Recreate entries exclusively from base rows.
fn restored_index_items(root_dir string, table TableDef, index SchemaIndexDef, rows []KVPair) ![]KVPair {
	codec := TypedRowCodec.new(table)
	column := index.value_column(table)!
	offset := encode_table_prefix(table.storage_name()).len
	prefix := encode_index_prefix(table.storage_name(), index.name)
	mut entries := map[string][]u8{}
	for item in rows {
		row := codec.decode(item.value)!
		mut values := []ColumnValue{}
		if index.is_field_selector() {
			if root_dir == '' {
				return error('legacy selector index requires the repository directory')
			}
			values = persistent_typed_index_values_from_row(root_dir, row, index, table)!
		} else {
			value, found := typed_index_value_lookup(row, index, table)!
			if !found { continue }
			values << value
		}
		payload := typed_index_stored_value(index, codec, row, item.value)!
		for value in values {
			encoded := TypedValueEncoder.encode_index_value(value, column)!
			key := build_index_entry_key(prefix, encoded, item.key[offset..])
			entries[key.bytestr()] = payload
		}
	}
	mut result := []KVPair{cap: entries.len}
	for key, value in entries {
		result << KVPair{ key: key.bytes(), value: value }
	}
	return result
}

// Only a private working tree changes. Opening or rolling back a transaction
// never publishes a migration, and a subset of specs leaves other tables alone.
fn upgrade_index_tree(tree Tree, specs []TypedTableSpec, root_dir string, cfg ChunkConfig) !Tree {
	if !legacy_in_tree(tree, legacy_index_scope.bytes())! { return tree }
	mut remove := [][]u8{}
	mut replacements := []KVPair{}
	for spec in specs {
		table := spec.table.storage_name()
		mut rows := []KVPair{}
		for index in spec.indexes {
			if index.is_fts() || index.is_embedding() { continue }
			old := legacy_prefix(table, index.name)
			if !legacy_in_tree(tree, old)! { continue }
			if rows.len == 0 { rows = tree.prefix_scan(encode_table_prefix(table), 0)! }
			remove << old
			remove << encode_index_prefix(table, index.name)
			replacements << restored_index_items(root_dir, spec.table, index, rows)!
		}
	}
	if remove.len == 0 { return tree }
	return replace_legacy_entries(tree, remove, replacements, cfg)
}

fn replace_legacy_entries(tree Tree, remove [][]u8, replacements []KVPair, cfg ChunkConfig) !Tree {
	mut items := replacements.clone()
	for item in tree.items()! {
		if !remove.any(has_prefix_bytes(item.key, it)) { items << item }
	}
	if items.len == 0 { return Tree{} }
	return Tree.build(items, cfg)
}

fn upgrade_split_index(tree Tree, rows Tree, table TableDef, index SchemaIndexDef, root_dir string) !Tree {
	if !legacy_in_tree(tree, legacy_prefix(table.storage_name(), index.name))! { return tree }
	entries := restored_index_items(root_dir, table, index, rows.items()!)!
	if entries.len == 0 { return Tree{} }
	return Tree.build(entries, ChunkConfig.default())
}

// A snapshot reader may have separate row and index roots. Give it an
// isolated overlay, never inserting reconstructed nodes into the journal,
// shared pending map, commit graph or published branch.
fn (mut db PersistentDatabase) snapshot_index_source(table TableDef, index SchemaIndexDef, rows_root string, index_root string) !(string, PersistentNodeStore) {
	mut store := db.engine.repository.node_store
	if !db.has_legacy_index(index_root, table.storage_name(), index.name)! {
		return index_root, store
	}
	prefix := encode_table_prefix(table.storage_name())
	rows := Tree.prefix_scan_in_byte_store(rows_root, prefix, prefix, 0, mut store)!
	items := restored_index_items(db.root_dir, table, index, rows)!
	if items.len == 0 { return '', store }
	tree := Tree.build(items, ChunkConfig.default())!
	mut overlay := PersistentNodeStore{ ...store, pending: store.pending.clone() }
	for node in tree.nodes.values() {
		overlay.pending[node.cid] = node.data
	}
	return tree.root.cid, overlay
}

fn upgrade_raw_indexes(schema SchemaView, indexes []SchemaIndexDef) !SchemaView {
	tree := schema.table.tree
	if indexes.len == 0 || !legacy_in_tree(tree, legacy_index_scope.bytes())! { return schema }
	name := schema.table.name
	mut remove := [][]u8{}
	mut entries := []KVPair{}
	for index in indexes {
		old := legacy_prefix(name, index.name)
		if !legacy_in_tree(tree, old)! { continue }
		remove << old
		prefix := encode_index_prefix(name, index.name)
		remove << prefix
		for item in tree.prefix_scan(schema.table.row_prefix(), 0)! {
			row := schema.codec.decode(item.value)!
			if row.has(index.column) {
				pk := decode_table_row_raw(schema.table, item)!.primary_key
				entries << KVPair{ key: build_index_entry_key(prefix, row.get(index.column)!, pk) }
			}
		}
	}
	if remove.len == 0 { return schema }
	next := replace_legacy_entries(tree, remove, entries, ChunkConfig.default())!
	return schema.with_table(TableView.new(next, name))
}

// Cache only the format, never a reconstructed tree. Root CIDs are immutable.
fn (mut db PersistentDatabase) has_legacy_index(root string, table string, index string) !bool {
	if root == '' { return false }
	key := 'v1:' + root + ':' + table + '|' + index
	if result := db.index_counts.get(key) { return result == 1 }
	found := has_legacy_entries(root, legacy_prefix(table, index), mut db.engine.repository.node_store)!
	db.index_counts.put(key, if found { 1 } else { 0 })
	return found
}
