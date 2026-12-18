module query

import storage

fn range_predicates(request Request) []storage.IndexRangePredicate {
	if request.filters.len < 2 || request.order_by.column_name != '' || request.filters.any(it.is_field_selector())
		|| (request.continuation_token == '' && (request.has_start_index_value || request.start_primary_key.len > 0)) {
		return []
	}
	return request.filters.map(storage.IndexRangePredicate{
		column: it.column_name
		op:     query_filter_op_name(it.op)
		value:  storage_value_query(it.value)
		second: storage_value_query(it.second_value)
	})
}

fn apply_index_choice(schema TableSchemaDef, request Request, choice storage.IndexChoice) !Plan {
	if choice.selected < 0 { return plan_validated_request(schema, request) }
	selected := choice.ranges[choice.selected]
	index := plan_index_by_name_query(schema, selected.index_name) or { return plan_validated_request(schema, request) }
	plan := plan_for_indexed_filter_request(schema, request, QueryBestFilterIndexMatch{ index: index, filter: request.filters[selected.filter_position] })
	return Plan{ ...plan, index_choice: choice }
}

fn session_cost_plan(session Session, mut db Database, spec QuerySpec, request Request) !Plan {
	if request.filters.len < 2 { return plan_request(spec, request) }
	validate_request_for_schema(spec.schema, request)!
	choice := session.session.choose_index(mut db.db, request.table_name, range_predicates(request), request.select_columns, request.continuation_token)!
	return apply_index_choice(spec.schema, request, choice)
}

// Unlike a schema-only preview, this reads the session's snapshot.
pub fn preview_plan_with_costs(session Session, mut db Database, request Request) !Plan {
	if request.general_fts.index_name != '' { return preview_plan_in_session(session, request) }
	spec := query_spec(session.session.table_spec(request.table_name)!, map[string]ProjectionDef{})
	return session_cost_plan(session, mut db, spec, request)
}

fn transaction_cost_plan(session Transaction, spec QuerySpec, request Request) !Plan {
	if request.filters.len < 2 { return plan_request(spec, request) }
	validate_request_for_schema(spec.schema, request)!
	choice := session.tx.choose_index(request.table_name, range_predicates(request), request.select_columns, request.continuation_token)!
	return apply_index_choice(spec.schema, request, choice)
}
