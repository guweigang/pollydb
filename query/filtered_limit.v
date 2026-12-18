module query

import storage
import time

fn filtered_batch_request(schema TableSchemaDef, plan Plan, request Request) ?storage.IndexBatchRequest {
	if plan.index_name == '' {
		return none
	}
	index := plan_index_by_name_query(schema, plan.index_name) or { return none }
	if index.is_field_selector() || index.is_fts() || index.is_json_path() { return none }
	columns := query_projected_fetch_columns_query(plan, request.select_columns)
	if plan.limit <= 0 && plan.index_filter.op !in [.between, .before, .after]
		&& (index.stores_row || !index.covers_projection(schema, columns)) {
		return none
	}
	return storage.IndexBatchRequest{
		recheck:     true
		columns:     columns
		op:          if plan.index_filter.column_name == '' { 'ordered' } else { query_filter_op_name(plan.index_filter.op) }
		value:       storage_value_query(plan.index_filter.value)
		second:      storage_value_query(plan.index_filter.second_value)
		reverse:     plan.order_by.direction == .desc
		has_anchor:  request.has_start_index_value
		anchor:      storage_value_query(request.start_index_value)
		primary_key: request.start_primary_key
	}
}

fn stream_filtered_rows(root string, schema TableSchemaDef, plan Plan, request Request, mut scan storage.IndexBatchCursor, sw time.StopWatch) !QueryFetchedProfile {
	mut matched := []QueryRow{}
	mut size := if plan.limit <= 0 { 512 } else if plan.post_filter_count > 0 { 64 } else if plan.limit < 512 { plan.limit + 1 } else { 512 }
	mut evaluated := 0
	mut skipped := 0
	mut filter_us := i64(0)
	// A continuation already seeks past the physical key. Reapplying
	// logical ordering would drop shorter values after their extensions.
	seeked := request.continuation_token != '' && request.has_start_index_value && request.start_primary_key.len > 0
	anchor_key := if seeked { []u8{} } else { request.start_primary_key }
	for plan.limit <= 0 || matched.len <= plan.limit {
		batch := scan.next_batch(size)!
		if batch.len == 0 { break }
		before := matched.len
		rows := query_rows_from_storage(batch)
		filter_sw := time.new_stopwatch()
		checked, ignored := filter_rows_query(root, schema, rows, request.filters,
			anchor_key, request.start_index_value, request.has_start_index_value && !seeked,
			plan.index_filter, plan.order_by, plan.limit, mut matched)!
		filter_us += filter_sw.elapsed().microseconds()
		evaluated += checked
		skipped += ignored
		if batch.len < size { break }
		if matched.len == before && size < 512 { size = if size > 256 { 512 } else { size * 2 } }
	}
	return QueryFetchedProfile{
		rows: matched
		filter_us: filter_us
		index_scan: scan.profile(evaluated, skipped, matched.len, plan.limit)
		scan_ms: (sw.elapsed().microseconds() - filter_us) / 1000
		scan_nodes: scan.nodes
		scan_leaves: scan.leaves
		scan_items: scan.items
	}
}
