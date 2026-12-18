module storage

// A scan is pinned to the reader's roots (or the transaction's immutable
// view). It resumes on the physical entry key, even when a batch has no hits.
pub struct IndexBatchRequest {
pub:
	columns     []string
	op          string
	value       ColumnValue
	second      ColumnValue
	reverse     bool
	has_anchor  bool
	anchor      ColumnValue
	primary_key []u8
}

pub struct IndexBatchCursor {
	columns   []string
	prefix    []u8
	index     SchemaIndexDef
	column    ColumnDef
	view      ?TypedIndexedSchemaView
	reverse   bool
	exact_len int
mut:
	reader BranchIndexReader
	cursor TreeCursor
	start  []u8
	end    []u8
	done   bool
pub mut:
	nodes  int
	leaves int
	items  int
}

fn new_index_batch(prefix []u8, index SchemaIndexDef, column ColumnDef, req IndexBatchRequest) !IndexBatchCursor {
	mut start := prefix.clone()
	mut end := prefix_upper_bound(prefix)!
	mut exact_len := 0
	if req.op == 'prefix' {
		start << TypedValueEncoder.encode_index_prefix(req.value, column)!
		end = prefix_upper_bound(start)!
	} else {
		encoded := TypedValueEncoder.encode_index_value(req.value, column)!
		entry := build_index_entry_key(prefix, encoded, [])
		match req.op {
			'eq' {
				start = entry.clone()
				end = prefix_upper_bound(entry)!
				exact_len = encoded.len
			}
			'after' { start = prefix_upper_bound(entry)! }
			'before' { end = entry.clone() }
			'between' {
				start = entry.clone()
				last := TypedValueEncoder.encode_index_value(req.second, column)!
				end = prefix_upper_bound(build_index_entry_key(prefix, last, []))!
			}
			else { return error('unsupported index batch operator: ${req.op}') }
		}
	}
	if req.has_anchor && req.primary_key.len > 0 {
		encoded := TypedValueEncoder.encode_index_value(req.anchor, column)!
		mut anchor := build_index_entry_key(prefix, encoded, req.primary_key)
		if req.reverse {
			if compare_key_bytes(anchor, end) < 0 { end = anchor.clone() }
		} else {
			// The immediate successor of K is K || 0, not the end of its prefix.
			anchor << u8(0)
			if compare_key_bytes(anchor, start) > 0 { start = anchor.clone() }
		}
	}
	return IndexBatchCursor{ columns: req.columns, prefix: prefix, index: index, column: column, start: start, end: end, reverse: req.reverse, exact_len: exact_len, done: compare_key_bytes(start, end) >= 0 }
}

pub fn (reader BranchIndexReader) batch_cursor(req IndexBatchRequest) !IndexBatchCursor {
	scan := new_index_batch(reader.index_prefix, reader.index, reader.index_column, req)!
	return IndexBatchCursor{ ...scan, reader: reader }
}

pub fn (session TransactionSession) index_batch_cursor(table string, name string, req IndexBatchRequest) !IndexBatchCursor {
	view := session.working_set.transaction().indexed_view(table)!
	index_view := view.index_view_by_name(name)!
	for index in view.indexes {
		if index.name != name { continue }
		scan := new_index_batch(index_view.entry_prefix(), index, index.value_column(view.schema.codec.table)!, req)!
		if scan.done { return scan }
		cursor := if req.reverse {
			index_view.tree.reverse_cursor(scan.start, scan.end, 0)!
		} else {
			index_view.tree.cursor(scan.start, scan.end, 0)!
		}
		return IndexBatchCursor{ ...scan, view: view, cursor: cursor }
	}
	return error('typed schema index not found: ${name}')
}

fn index_separator(suffix []u8, column ColumnDef, exact_len int) !int {
	mut pos := exact_len
	if pos == 0 && suffix.len > 0 {
		if suffix[0] == 0 {
			pos = 1
		} else if column.typ in [.i64_, .f32_, .f64_] {
			pos = 9
		} else if column.typ == .bool_ {
			pos = 2
		}
	}
	if pos == 0 { pos = bytes_index_byte(suffix, `|`) or { -1 } }
	if pos < 0 || pos >= suffix.len || suffix[pos] != `|` {
		return error('invalid index key without primary-key separator')
	}
	return pos
}

pub fn (mut scan IndexBatchCursor) next_batch(size int) ![]TypedSchemaRow {
	if size <= 0 { return error('batch size must be positive') }
	if scan.done { return []TypedSchemaRow{} }
	if view := scan.view {
		mut rows := []TypedSchemaRow{cap: size}
		for rows.len < size {
			item := scan.cursor.next() or {
				if err.msg() != 'iterator exhausted' { return err }
				scan.done = true
				break
			}
			scan.items++
			suffix := item.key[scan.prefix.len..]
			pos := index_separator(suffix, scan.column, scan.exact_len)!
			entry := IndexEntry{ index_key: suffix[..pos], primary_key: suffix[pos + 1..], value: item.value }
			rows << typed_schema_row_from_index_entry(view, scan.index, entry, scan.columns)!
		}
		return rows
	}
	items, stats := Tree.ordered_scan_in_byte_store_with_stats(scan.reader.index_root_cid, scan.start, scan.end, size, scan.reverse, mut scan.reader.node_store)!
	scan.nodes += stats.nodes_read
	scan.leaves += stats.leaves_visited
	scan.items += stats.items_examined
	if items.len < size {
		scan.done = true
	} else if scan.reverse {
		scan.end = items.last().key.clone()
	} else {
		scan.start = items.last().key.clone()
		scan.start << u8(0)
	}
	return scan.reader.rows_from_index_items(items, scan.columns, scan.exact_len)
}
