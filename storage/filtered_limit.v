module storage

import time

fn filtered_batch_request(spec TypedTableSpec, plan QueryPlan, request QueryRequest) ?IndexBatchRequest {
	if plan.limit <= 0 || plan.index_filter.column_name == '' || (plan.post_filter_count == 0 && !request.has_start_index_value && request.start_primary_key.len == 0) {
		return none
	}
	index := query_index_by_name(spec, plan.index_name) or { return none }
	if index.is_field_selector() || index.is_fts() || index.is_json_path() { return none }
	return IndexBatchRequest{
		columns:     query_projected_fetch_columns(plan, request.select_columns)
		op:          query_filter_op_name(plan.index_filter.op)
		value:       plan.index_filter.value
		second:      plan.index_filter.second_value
		reverse:     plan.order_by.direction == .desc
		has_anchor:  request.has_start_index_value
		anchor:      request.start_index_value
		primary_key: request.start_primary_key
	}
}

fn stream_filtered_rows(root string, spec TypedTableSpec, plan QueryPlan, request QueryRequest, mut scan IndexBatchCursor, sw time.StopWatch) !ProfiledQueryRows {
	mut matched := []TypedSchemaRow{}
	mut size := 64
	for matched.len <= plan.limit {
		batch := scan.next_batch(size)!
		if batch.len == 0 { break }
		filtered := filter_query_rows(root, spec.table, batch, request.filters, request.start_primary_key, request.start_index_value, request.has_start_index_value, plan.index_filter, plan.order_by, plan.limit - matched.len + 1)!
		matched << filtered.rows
		if batch.len < size { break }
		if filtered.rows.len == 0 && size < 512 { size *= 2 }
	}
	return ProfiledQueryRows{ rows: matched, scan_ms: sw.elapsed().milliseconds(), scan_nodes: scan.nodes, scan_leaves: scan.leaves, scan_items: scan.items }
}
