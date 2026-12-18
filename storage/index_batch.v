module storage

// A scan is pinned to the reader's roots (or the transaction's immutable
// view). It resumes on the physical entry key, even when a batch has no hits.
pub struct IndexBatchRequest {
pub:
	composite   CompositeRange
	// Retained for source compatibility. V2 bounds are exact without widening.
	recheck     bool
	columns     []string
	op          string
	value       ColumnValue
	second      ColumnValue
	reverse     bool
	has_anchor  bool
	anchor      ColumnValue
	primary_key []u8
}

// IndexScanProfile counts logical rows, including the extra match used
// to decide has_more. The final batch can materialize more rows than needed.
pub struct IndexScanProfile {
pub:
	measured         bool
	batches          int
	candidate_rows   int
	base_rows        int
	anchor_skips     int
	evaluated_rows   int
	matched_rows     int
	stopped_at_limit bool
}

// Selectivity is measured over candidates that reached the predicates.
pub fn (profile IndexScanProfile) selectivity() ?f64 {
	if !profile.measured || profile.evaluated_rows == 0 { return none }
	return f64(profile.matched_rows) / f64(profile.evaluated_rows)
}

pub struct IndexBatchCursor {
	columns   []string
	prefix    []u8
	index     SchemaIndexDef
	column    ColumnDef
	view      ?TypedIndexedSchemaView
	reverse   bool
mut:
	reader BranchIndexReader
	cursor TreeCursor
	start  []u8
	end    []u8
	done   bool
	batches int
	candidates int
	base_rows int
pub mut:
	nodes  int
	leaves int
	items  int
}

fn new_index_batch(prefix []u8, index SchemaIndexDef, column ColumnDef, req IndexBatchRequest) !IndexBatchCursor {
	mut start := prefix.clone()
	mut end := prefix_upper_bound(prefix)!
	if req.op == 'composite' {
		if !index.is_composite() || index.name != req.composite.index || index.key_columns != req.composite.keys || req.has_anchor {
			return error('invalid composite scan bounds')
		}
		append_index_component(mut start, req.composite.start)
		end = prefix.clone()
		append_index_component(mut end, req.composite.end)
	} else if req.op == 'prefix' {
		append_index_component(mut start, TypedValueEncoder.encode_index_prefix(req.value, column)!)
		end = prefix_upper_bound(start)!
	} else if req.op != 'ordered' {
		encoded := TypedValueEncoder.encode_index_value(req.value, column)!
		entry := build_index_entry_key(prefix, encoded, [])
		match req.op {
			'eq' {
				start = entry.clone()
				end = prefix_upper_bound(entry)!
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
	if req.has_anchor {
		encoded := TypedValueEncoder.encode_index_value(req.anchor, column)!
		mut anchor := build_index_entry_key(prefix, encoded, req.primary_key)
		if req.reverse {
			if req.primary_key.len == 0 { anchor = prefix_upper_bound(anchor)! }
			if compare_key_bytes(anchor, end) < 0 { end = anchor.clone() }
		} else {
			// The immediate successor of K is K || 0, not the end of its prefix.
			if req.primary_key.len > 0 { anchor << u8(0) }
			if compare_key_bytes(anchor, start) > 0 { start = anchor.clone() }
		}
	}
	return IndexBatchCursor{ columns: req.columns, prefix: prefix, index: index, column: column, start: start, end: end, reverse: req.reverse, done: compare_key_bytes(start, end) >= 0 }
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

pub fn (scan IndexBatchCursor) profile(evaluated int, skipped int, matches int, limit int) IndexScanProfile {
	return IndexScanProfile{
		measured: true
		batches: scan.batches
		candidate_rows: scan.candidates
		base_rows: scan.base_rows
		anchor_skips: skipped
		evaluated_rows: evaluated
		matched_rows: matches
		stopped_at_limit: limit > 0 && matches > limit
	}
}

pub fn (mut scan IndexBatchCursor) next_batch(size int) ![]TypedSchemaRow {
	if size <= 0 { return error('batch size must be positive') }
	if scan.done { return []TypedSchemaRow{} }
	if view := scan.view {
		tuple := scan.index.composite_projection(view.schema.codec.table, scan.columns)
		key_only := scan.index.key_covers_columns(scan.column, scan.columns)
		can_cover := if scan.columns.len == 0 { !scan.index.stores_projected_row() } else { scan.index.can_cover_columns(scan.columns) }
		mut rows := []TypedSchemaRow{cap: size}
		for rows.len < size {
			item := scan.cursor.next() or {
				if err.msg() != 'iterator exhausted' { return err }
				scan.done = true
				break
			}
			scan.items++
			suffix := item.key[scan.prefix.len..]
			index_key, primary_key := split_index_suffix(suffix)!
			entry := IndexEntry{ index_key: index_key, primary_key: primary_key, value: item.value }
			if key_only {
				mut data := TypedRowData.new()
				decode_index_column(mut data, scan.column, entry.index_key)!
				rows << TypedSchemaRow{ primary_key: entry.primary_key, data: data }
				continue
			}
			if tuple.available(entry.value) {
				data := tuple.decode(view.schema.codec, entry.index_key, entry.value)!
				rows << TypedSchemaRow{ primary_key: entry.primary_key, data: data }
				continue
			}
			rows << typed_schema_row_from_index_entry(view, scan.index, entry, scan.columns)!
			if !can_cover || item.value.len == 0 { scan.base_rows++ }
		}
		if rows.len > 0 { scan.batches++ }
		scan.candidates += rows.len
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
	rows, base_rows := scan.reader.rows_from_index_items_counted(items, scan.columns)!
	if rows.len > 0 { scan.batches++ }
	scan.candidates += rows.len
	scan.base_rows += base_rows
	return rows
}
