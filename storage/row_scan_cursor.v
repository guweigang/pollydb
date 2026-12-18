module storage

// ByteStorePrefixCursor holds only the nodes on the active path to a leaf.
struct ByteStorePrefixCursor {
	prefix []u8
	limit  int
mut:
	path    []ByteStorePathStep
	index   int
	yielded int
	done    bool
}

fn ByteStorePrefixCursor.new(root_cid string, prefix []u8, limit int, mut node_store NodeByteStore) !ByteStorePrefixCursor {
	if root_cid == '' {
		return ByteStorePrefixCursor{ done: true }
	}
	path, _ := Tree.byte_store_path_to_leaf(root_cid.bytes(), prefix, mut node_store)!
	leaf := path[path.len - 1].layout
	return ByteStorePrefixCursor{
		prefix: prefix.clone()
		path:   path
		index:  leaf.bound_index(prefix, false)
		limit:  limit
	}
}

fn (mut cursor ByteStorePrefixCursor) next(mut node_store NodeByteStore) !(KVPair, bool) {
	if cursor.done || (cursor.limit > 0 && cursor.yielded >= cursor.limit) {
		return KVPair{}, false
	}
	for {
		leaf := cursor.path[cursor.path.len - 1].layout
		if cursor.index >= leaf.item_count {
			_, more := Tree.byte_store_advance_leaf_path(mut cursor.path, mut node_store)!
			if !more {
				cursor.done = true
				return KVPair{}, false
			}
			cursor.index = 0
			continue
		}
		key := leaf.key_view(cursor.index)
		if !has_prefix_bytes(key, cursor.prefix) {
			cursor.done = true
			return KVPair{}, false
		}
		item := KVPair{ key: key, value: leaf.value_view(cursor.index) }
		cursor.index++
		cursor.yielded++
		return item, true
	}
	return KVPair{}, false
}

// BranchRowScanCursor reads the published branch snapshot without loading
// its full tree. A matching index supplies primary keys for base-row reads.
pub struct BranchRowScanCursor {
	row_root_cid string
	row_prefix   []u8
	codec        TypedRowCodec
	indexed      bool
mut:
	projection TableProjection
	cursor     ByteStorePrefixCursor
	node_store PersistentNodeStore
}

pub fn (mut reader BranchTableReader) scan_cursor(limit int) !BranchRowScanCursor {
	cursor := ByteStorePrefixCursor.new(reader.root_cid, reader.row_prefix, limit,
		mut reader.node_store)!
	return BranchRowScanCursor{
		row_root_cid: reader.root_cid
		row_prefix:   reader.row_prefix
		codec:        reader.codec
		cursor:       cursor
		node_store:   reader.node_store
	}
}

pub fn (mut reader BranchIndexReader) equality_cursor(value ColumnValue, limit int) !BranchRowScanCursor {
	encoded := TypedValueEncoder.encode_index_value(value, reader.index_column)!
	mut prefix := reader.index_prefix.clone()
	prefix << encoded
	prefix << u8(`|`)
	cursor := ByteStorePrefixCursor.new(reader.index_root_cid, prefix, limit, mut reader.node_store)!
	return BranchRowScanCursor{
		row_root_cid: reader.row_root_cid
		row_prefix:   reader.row_prefix
		codec:        reader.codec
		indexed:      true
		cursor:       cursor
		node_store:   reader.node_store
	}
}

pub fn (mut cursor BranchRowScanCursor) next_row() !(TypedSchemaRow, bool) {
	item, found := cursor.cursor.next(mut cursor.node_store)!
	if !found {
		return TypedSchemaRow{}, false
	}
	key := item.key[cursor.cursor.prefix.len..].clone()
	payload := if cursor.indexed {
		Tree.lookup_in_byte_store(cursor.row_root_cid, database_row_key_with_prefix(cursor.row_prefix,
			key), mut cursor.node_store)!.value
	} else {
		item.value
	}
	return TypedSchemaRow{ primary_key: key, data: cursor.projection.decode(cursor.codec, payload)! }, true
}

// The decoder consumes the value before the next cursor advance. Keep
// ownership of the returned key without cloning the full encoded row.
fn (mut cursor TableCursor) next_for_decode() !TableRow {
	item := cursor.cursor.next()!
	return decode_table_row_raw(cursor.view, item)
}

pub fn (mut cursor TypedTableCursor) next_row() !(TypedSchemaRow, bool) {
	row := cursor.cursor.next_for_decode() or {
		if err.msg() == 'iterator exhausted' {
			return TypedSchemaRow{}, false
		}
		return err
	}
	return TypedSchemaRow{ primary_key: row.primary_key.clone(), data: cursor.projection.decode(cursor.view.schema.codec, row.value)! }, true
}

pub struct TransactionIndexScanCursor {
	view    TypedIndexedSchemaView
	index   SchemaIndexDef
	encoded []u8
	prefix  []u8
mut:
	cursor TreeCursor
}

pub fn (session TransactionSession) equality_index_cursor(table_name string, index_name string, value ColumnValue, limit int) !TransactionIndexScanCursor {
	view := session.working_set.transaction().indexed_view(table_name)!
	for index in view.indexes {
		if index.name == index_name {
			encoded := TypedValueEncoder.encode_index_value(value, index.value_column(view.schema.codec.table)!)!
			index_view := view.index_view_by_name(index_name)!
			mut prefix := index_view.entry_prefix()
			prefix << encoded
			prefix << u8(`|`)
			return TransactionIndexScanCursor{
				view:    view
				index:   index
				encoded: encoded
				prefix:  prefix
				cursor:  index_view.tree.prefix_cursor(prefix, limit)!
			}
		}
	}
	return error('typed schema index not found: ${index_name}')
}

pub fn (mut scan TransactionIndexScanCursor) next_row() !(TypedSchemaRow, bool) {
	item := scan.cursor.next() or {
		if err.msg() == 'iterator exhausted' {
			return TypedSchemaRow{}, false
		}
		return err
	}
	entry := IndexEntry{
		index_key:   scan.encoded
		primary_key: item.key[scan.prefix.len..].clone()
		value:       item.value
	}
	return typed_schema_row_from_index_entry(scan.view, scan.index, entry, []string{})!, true
}

pub fn (mut reader SnapshotTableReader) scan_cursor(limit int) !BranchRowScanCursor {
	cursor := ByteStorePrefixCursor.new(reader.root_cid, reader.row_prefix, limit,
		mut reader.node_store)!
	return BranchRowScanCursor{
		row_root_cid: reader.root_cid
		row_prefix:   reader.row_prefix
		codec:        reader.codec
		cursor:       cursor
		node_store:   reader.node_store
	}
}
