module storage

import core

// Positions refer to the original filter list, including unindexed filters.
pub struct IndexRangePredicate {
pub:
	column string
	op     string
	value  ColumnValue
	second ColumnValue = NullValue{}
}

pub struct IndexRangeCost {
pub:
	index_name      string
	filter_position int
	entries         int
	base_rows       int
	work            i64
}

pub struct IndexChoice {
pub:
	ranges       []IndexRangeCost
	selected     int = -1
	token_pinned bool
}

struct IndexOption {
	index    SchemaIndexDef
	position int
	score    int
	covers   bool
}

fn index_options(spec TypedTableSpec, predicates []IndexRangePredicate, selection []string) []IndexOption {
	needed := core.query_fetch_columns(selection, predicates.map(it.column), '')
	mut options := []IndexOption{}
	for i, pred in predicates {
		filter := QueryFilter{ column_name: pred.column, op: query_filter_op_from_name(pred.op), value: pred.value, second_value: pred.second }
		index := best_index_for_filter_for_projection(spec, filter, needed) or { continue }
		if index.is_field_selector() || index.is_json_path() || index.is_embedding() || index.is_fts() || index.is_composite() {
			continue
		}
		options << IndexOption{
			index:    index
			position: i
			score:    query_index_score(spec, index, filter, needed)
			covers:   index.covers_projection(spec.table, needed)
		}
	}
	return options
}

// Root identity includes the physical split index when present. Bound
// cache memory even for long user keys, and length-frame binary endpoints.
fn index_range_count(root string, start []u8, end []u8, mut store NodeByteStore, mut cache core.FifoCache[int]) !int {
	if root.len == 0 { return 0 }
	if cache.capacity == 0 || start.len + end.len > 1024 {
		return Tree.count_range_in_byte_store(root, start, end, mut store)
	}
	key := '${root.len}:${root}${start.len}:${start.bytestr()}${end.bytestr()}'
	if cached := cache.get(key) { return cached }
	count := Tree.count_range_in_byte_store(root, start, end, mut store)!
	cache.put(key, count)
	return count
}

// Read only the two boundary paths. Interior subtrees contribute their
// recorded item counts. LIMIT cannot cap the range before residual filters.
fn choose_index_ranges(spec TypedTableSpec, options []IndexOption, predicates []IndexRangePredicate, token string, roots []string, mut store NodeByteStore, mut cache core.FifoCache[int]) !IndexChoice {
	mut ranges := []IndexRangeCost{}
	mut selected := -1
	mut best_score := -1
	anchor := if token.len > 0 {
		decode_query_continuation_token(token)!
	} else {
		QueryContinuationDto{}
	}
	for i, option in options {
		pred := predicates[option.position]
		if token.len > 0 && (anchor.column_name != pred.column || anchor.query_kind != pred.op) {
			continue
		}
		index := option.index
		prefix := database_index_entry_prefix(spec.table.storage_name(), index.name)
		bounds := new_index_batch(prefix, index, index.value_column(spec.table)!, IndexBatchRequest{ recheck: true, op: pred.op, value: pred.value, second: pred.second })!
		root := roots[i]
		count := if bounds.done || root.len == 0 {
			0
		} else {
			index_range_count(root, bounds.start, bounds.end, mut store, mut cache)!
		}
		// An absent index on an imported snapshot is not evidence of a
		// selective predicate. Keep the existing plan in that case.
		if count == 0 && token.len == 0 && (root.len == 0 || index_range_count(root, bounds.prefix, prefix_upper_bound(bounds.prefix)!, mut store, mut cache)! == 0) {
			return IndexChoice{}
		}
		lookups := if option.covers { 0 } else { count }
		work := i64(count) + lookups
		if selected < 0 || work < ranges[selected].work || (work == ranges[selected].work && option.score > best_score) {
			selected = ranges.len
			best_score = option.score
		}
		ranges << IndexRangeCost{ index_name: option.index.name, filter_position: option.position, entries: count, base_rows: lookups, work: work }
	}
	return IndexChoice{ ranges: ranges, selected: selected, token_pinned: token.len > 0 }
}

pub fn (session DatabaseSession) choose_index(mut db PersistentDatabase, table string, predicates []IndexRangePredicate, selection []string, token string) !IndexChoice {
	if predicates.len < 2 { return IndexChoice{} }
	spec := session.table_spec(table)!
	options := index_options(spec, predicates, selection)
	if options.len < 2 { return IndexChoice{} }
	commit := if session.commit_cid != '' {
		db.engine.commit_by_cid(session.commit_cid)!
	} else {
		db.engine.checkout(session.branch_name)!
	}
	mut roots := []string{}
	for option in options {
		root := typed_index_reader_index_root_cid(commit, spec.table.storage_name(), option.index.name, commit.root_cid)
		// Avoid rebuilding every legacy candidate just to estimate its cost.
		// The selected reader reconstructs its own index from the pinned rows.
		if db.has_legacy_index(root, spec.table.storage_name(), option.index.name)! { return IndexChoice{} }
		roots << root
	}
	return choose_index_ranges(spec, options, predicates, token, roots, mut db.engine.repository.node_store, mut db.index_counts)
}

struct TransactionRangeStore {
	nodes TreeNodeIndex
}

fn (mut store TransactionRangeStore) get_bytes(cid []u8) ![]u8 {
	node := store.nodes.get(cid.bytestr()) or { return error('missing transaction range node: ${cid.bytestr()}') }
	return node.data
}

pub fn (session TransactionSession) choose_index(table string, predicates []IndexRangePredicate, selection []string, token string) !IndexChoice {
	if predicates.len < 2 { return IndexChoice{} }
	spec := session.table_spec(table)!
	options := index_options(spec, predicates, selection)
	if options.len < 2 { return IndexChoice{} }
	tree := session.working_set.transaction().current_tree()
	mut store := TransactionRangeStore{ nodes: tree.nodes }
	roots := []string{len: options.len, init: tree.root.cid}
	mut cache := core.FifoCache[int]{}
	return choose_index_ranges(spec, options, predicates, token, roots, mut store, mut cache)
}

fn query_range_predicates(request QueryRequest) []IndexRangePredicate {
	if request.filters.len < 2 || request.order_by.column_name != '' || request.filters.any(it.is_field_selector())
		|| (request.continuation_token == '' && (request.has_start_index_value || request.start_primary_key.len > 0)) {
		return []
	}
	return request.filters.map(IndexRangePredicate{
		column: it.column_name
		op:     query_filter_op_name(it.op)
		value:  it.value
		second: it.second_value
	})
}

fn query_apply_index_choice(spec TypedTableSpec, request QueryRequest, choice IndexChoice) !QueryPlan {
	if choice.selected < 0 { return plan_validated_query(spec, request) }
	selected := choice.ranges[choice.selected]
	index := query_index_by_name(spec, selected.index_name) or { return plan_validated_query(spec, request) }
	plan := query_plan_for_indexed_filter_request(spec, request, QueryBestFilterIndexMatch{ index: index, filter: request.filters[selected.filter_position] })
	return QueryPlan{ ...plan, index_choice: choice }
}

fn (session TransactionSession) query_cost_plan(spec TypedTableSpec, request QueryRequest) !QueryPlan {
	if request.filters.len < 2 { return plan_query_request(spec, request) }
	validate_query_request(spec, request)!
	choice := session.choose_index(request.table_name, query_range_predicates(request), request.select_columns, request.continuation_token)!
	return query_apply_index_choice(spec, request, choice)
}
