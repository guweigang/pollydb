module storage

// A scan is pinned to the reader's roots (or the transaction's immutable
// view). It resumes on the physical entry key, even when a batch has no hits.
pub struct IndexBatchRequest {
pub:
	composite   CompositeRange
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
	exact_len int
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

// Variable-width values are followed by '|'. A shorter value can sort
// after an extension (e.g. "r|" after "rare|"). For predicates rechecked
// on rows, include every possible proper prefix of the upper endpoint.
// The first byte below '|' determines the largest such physical key.
fn rechecked_upper_bound(prefix []u8, value []u8) ![]u8 {
	for i in 1 .. value.len {
		if value[i] < u8(`|`) {
			return prefix_upper_bound(build_index_entry_key(prefix, value[..i], []))
		}
	}
	return prefix_upper_bound(build_index_entry_key(prefix, value, []))
}

fn new_index_batch(prefix []u8, index SchemaIndexDef, column ColumnDef, req IndexBatchRequest) !IndexBatchCursor {
	mut start := prefix.clone()
	mut end := prefix_upper_bound(prefix)!
	mut exact_len := 0
	if req.op == 'composite' {
		if !index.is_composite() || index.name != req.composite.index || index.key_columns != req.composite.keys || req.has_anchor {
			return error('invalid composite scan bounds')
		}
		start << req.composite.start
		end = prefix.clone()
		end << req.composite.end
	} else if req.op == 'prefix' {
		start << TypedValueEncoder.encode_index_prefix(req.value, column)!
		end = prefix_upper_bound(start)!
	} else if req.op != 'ordered' {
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
		if req.recheck && column.typ in [.string_, .bytes_, .enum_, .datetime_] {
			if req.op in ['after', 'between'] {
				start = prefix.clone()
				start << encoded
			}
			if req.op in ['before', 'between'] {
				upper := if req.op == 'before' { encoded } else { TypedValueEncoder.encode_index_value(req.second, column)! }
				end = rechecked_upper_bound(prefix, upper)!
			}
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
			pos := index_separator(suffix, scan.column, scan.exact_len)!
			entry := IndexEntry{ index_key: suffix[..pos], primary_key: suffix[pos + 1..], value: item.value }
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
	rows, base_rows := scan.reader.rows_from_index_items_counted(items, scan.columns, scan.exact_len)!
	if rows.len > 0 { scan.batches++ }
	scan.candidates += rows.len
	scan.base_rows += base_rows
	return rows
}
