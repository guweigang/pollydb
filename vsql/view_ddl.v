module vsql

import time

pub struct ViewDefinition {
pub:
	name              Identifier
	definition_schema string
	query             string
	columns           []string
	projection_ids    []string
	references        []Identifier
	builtin           bool
	listed            bool
	wire_types        map[string]int
	pg_identifiers    bool
}

struct CreateViewStatement {
	name    Identifier
	query   QueryExpression
	columns []Identifier
	replace bool
mut:
	source string
}

struct DropViewStatement {
	name    Identifier
	cascade bool
}

@[heap]
struct ViewDependencies {
mut:
	references []Identifier
}

// Keep the query text from the input, including quoted identifiers and string
// literals, so it can be planned again against the selected branch snapshot.
fn view_definition_source(tokens []Token, source string) !string {
	mut start := 0
	for i, token in tokens {
		if start == 0 && token.token == token_as {
			start = token.end
		}
		if start > 0 && token.token == token_operator_colon {
			return sqlstate_42601('a view definition cannot use host parameters')
		}
		if start > 0 && token.token == token_next && i + 2 < tokens.len
			&& tokens[i + 1].token == token_value && tokens[i + 2].token == token_for {
			return sqlstate_42601('a view definition cannot allocate sequence values')
		}
	}
	if start == 0 {
		return sqlstate_42601('missing view query')
	}
	chars := source.trim(';').runes()
	return chars[start..tokens.last().end].string().trim_space()
}

fn (stmt CreateViewStatement) execute(mut conn Connection, elapsed_parse time.Duration) !Result {
	timer := start_timer()
	resolved := conn.resolve_schema_identifier(stmt.name)!
	mut catalog := conn.catalog()
	name := conn.pg_catalog_relation_name(catalog, resolved)!
	if mut backend := catalog.backend {
		if _ := catalog.lookup_table(name) {
			return sqlstate_42p07(name.str())
		}
		existing := catalog.lookup_view(name)
		if previous := existing {
			if !stmt.replace {
				return sqlstate_42p07(name.str())
			}
			if previous.builtin {
				return error_with_code('system view is read-only: ${name}', sqlstate_to_int('0A000'))
			}
		}

		params := map[string]Value{}
		original := *conn
		mut dependencies := &ViewDependencies{}
		mut scoped := &Connection{
			...original
			strict_column_scope: true
			view_dependencies: dependencies
		}
		mut plan := create_query_expression_plan(stmt.query, params, mut scoped, Correlation{})!
		plan.validate_view_query()!
		source_names := plan.columns().map(it.name.sub_entity_name)
		validate_view_output_names(source_names)!
		columns := if stmt.columns.len > 0 {
			stmt.columns.map(it.sub_entity_name)
		} else {
			source_names
		}
		if columns.len != source_names.len {
			return sqlstate_42601('view column list does not match the query output')
		}
		validate_view_output_names(columns)!
		collect_view_query_references(stmt.query, conn, mut dependencies.references)!
		definition := ViewDefinition{
			name:              name
			definition_schema: conn.current_schema
			query:             stmt.source
			columns:           columns
			projection_ids:    plan.columns().map(it.name.id())
			references:        dependencies.references
			pg_identifiers:    conn.pg_identifiers
		}
		if previous := existing {
			old_plan := create_view_plan(previous, params, mut conn)!
			validate_replacement_columns(previous.columns, old_plan.table.columns, columns,
				plan.columns())!
			if columns.len > previous.columns.len {
				validate_dependent_views(definition, backend.view_dependents(name), mut conn)!
			}
			backend.replace_view(definition)!
		} else {
			backend.create_view(definition)!
		}
		return new_result_msg('CREATE VIEW 1', elapsed_parse, timer.elapsed())
	}
	return error_with_code('view DDL requires an external storage backend', sqlstate_to_int('0A000'))
}

fn validate_dependent_views(definition ViewDefinition, dependents []Identifier, mut conn Connection) ! {
	if dependents.len == 0 {
		return
	}
	original := *conn
	catalog := *conn.catalog()
	// Replan against the candidate definition before modifying the transaction catalog.
	mut overlay := &CatalogConnection{...catalog, builtin_views: catalog.builtin_views.clone()}
	overlay.builtin_views[definition.name.storage_id()] = definition
	mut scoped := &Connection{...original, catalogs: original.catalogs.clone()}
	scoped.catalogs[definition.name.catalog_name] = overlay
	for name in dependents {
		view := overlay.lookup_view(name) or { return sqlstate_42p01('view', name.str()) }
		replanned := create_view_plan(view, map[string]Value{}, mut scoped) or {
			return error_with_code('replacement would invalidate dependent view ${name}: ${err.msg()}',
				sqlstate_to_int('2BP01'))
		}
		existing := create_view_plan(view, map[string]Value{}, mut conn)!
		validate_replacement_columns(view.columns, existing.table.columns, view.columns,
			replanned.table.columns)!
	}
}

fn validate_replacement_columns(old_names []string, old_columns []Column, names []string, columns []Column) ! {
	if names.len < old_names.len {
		return error_with_code('cannot drop columns from a view', sqlstate_to_int('42P16'))
	}
	for i, name in old_names {
		if names[i] != name {
			return error_with_code('cannot change name of view column ${name}', sqlstate_to_int('42P16'))
		}
		before, after := old_columns[i].typ, columns[i].typ
		if before.typ != after.typ || before.size != after.size || before.scale != after.scale
			|| before.pg_oid != after.pg_oid {
			return error_with_code('cannot change data type of view column ${name}', sqlstate_to_int('42P16'))
		}
	}
}

fn (stmt DropViewStatement) execute(mut conn Connection, elapsed_parse time.Duration) !Result {
	timer := start_timer()
	resolved := conn.resolve_schema_identifier(stmt.name)!
	mut catalog := conn.catalog()
	name := conn.pg_catalog_relation_name(catalog, resolved)!
	if name.storage_id() in catalog.builtin_views {
		return error_with_code('system view is read-only: ${name}', sqlstate_to_int('0A000'))
	}
	if mut backend := catalog.backend {
		backend.drop_view(name, stmt.cascade)!
		return new_result_msg('DROP VIEW 1', elapsed_parse, timer.elapsed())
	}
	return error_with_code('view DDL requires an external storage backend', sqlstate_to_int('0A000'))
}

fn validate_view_output_names(names []string) ! {
	mut seen := map[string]bool{}
	for name in names {
		if name == '' || name in seen {
			return sqlstate_42601('invalid or duplicate view output column: ${name}')
		}
		seen[name] = true
	}
}

fn collect_view_query_references(query QueryExpression, conn &Connection, mut references []Identifier) ! {
	collect_view_query_scope(query, conn, map[string]bool{}, mut references)!
}

fn collect_view_query_scope(query QueryExpression, conn &Connection, visible map[string]bool, mut references []Identifier) ! {
	mut common := visible.clone()
	for table in query.common {
		if cte_query := table.query {
			collect_view_query_scope(*cte_query, conn, common, mut references)!
		}
		common[table.name.sub_entity_name] = true
	}
	if query.body is QuerySpecification {
		if from_clause := query.body.table_expression.from_clause {
			collect_view_table_references(*from_clause, conn, common, mut references)!
		}
	}
	if query.body is SetQuery {
		collect_view_query_scope(QueryExpression{body: *query.body.left}, conn, common, mut references)!
		collect_view_query_scope(QueryExpression{body: *query.body.right}, conn, common, mut references)!
	}
	if query.body is ParenthesizedQuery {
		collect_view_query_scope(*query.body.query, conn, common, mut references)!
	}
}

fn collect_view_table_references(table TableReference, conn &Connection, common map[string]bool, mut references []Identifier) ! {
	match table {
		QualifiedJoin {
			collect_view_table_references(*table.left_table, conn, common, mut references)!
			collect_view_table_references(*table.right_table, conn, common, mut references)!
		}
		TablePrimary {
			match table.body {
				Identifier {
					name := table.body
					if name.schema_name == '' && name.catalog_name == '' && name.entity_name in common {
						return
					}
					reference := conn.resolve_identifier(name)
					if !references.any(it.id() == reference.id()) {
						references << reference
					}
				}
				SnapshotTableReference {
					reference := conn.resolve_identifier(table.body.table)
					if !references.any(it.id() == reference.id()) {
						references << reference
					}
				}
				RoutineInvocation {
					call := table.body
					if call.function_name != 'POLLY_LOG' {
						argument := call.args[0] or {
							return sqlstate_42601('table function requires a source table')
						}
						primary := scan_value_primary(argument) or {
							return sqlstate_42601('view table function source must be a string literal')
						}
						if primary !is ValueSpecification {
							return sqlstate_42601('view table function source must be a string literal')
						}
						specification := primary as ValueSpecification
						literal := match specification {
							Value { specification }
							else {
								return sqlstate_42601('view table function source must be a string literal')
							}
						}
						if !literal.typ.uses_string() {
							return sqlstate_42601('view table function source must be a string literal')
						}
						ident := new_table_identifier(literal.string_value())!
						reference := conn.resolve_identifier(ident)
						if !references.any(it.id() == reference.id()) {
							references << reference
						}
					}
				}
				QueryExpression {
					collect_view_query_scope(table.body, conn, common, mut references)!
				}
			}
		}
	}
}

// register_builtin_view installs a read-only view in this connection's catalog.
pub fn (mut conn Connection) register_builtin_view(view_name string, query string, wire_types map[string]int, listed ...bool) ! {
	name := conn.resolve_schema_identifier(new_table_identifier(view_name)!)!
	mut catalog := conn.catalogs[name.catalog_name] or { return sqlstate_3d000(name.catalog_name) }
	catalog.virtual_tables.delete(name.storage_id())
	catalog.builtin_views[name.storage_id()] = ViewDefinition{
		name:              name
		definition_schema: name.schema_name
		query:             query
		builtin:           true
		listed:            listed.len > 0 && listed[0]
		wire_types:        wire_types
	}
}

fn (catalog CatalogConnection) lookup_view(name Identifier) ?ViewDefinition {
	if view := catalog.builtin_views[name.storage_id()] {
		return view
	}
	if backend := catalog.backend {
		return backend.lookup_view(name)
	}
	return none
}

// catalog_view_definition reads the saved view from the active catalog.
pub fn (catalog CatalogConnection) catalog_view_definition(name Identifier) ?ViewDefinition {
	return catalog.lookup_view(name)
}

// describe_catalog_view resolves output columns against the caller's active
// catalog snapshot. It plans the stored definition without executing it.
pub fn (mut conn Connection) describe_catalog_view(name Identifier) ![]Column {
	catalog := conn.catalog()
	view := catalog.lookup_view(name) or { return sqlstate_42p01('view', name.str()) }
	plan := create_view_plan(view, map[string]Value{}, mut conn)!
	return []Column(plan.table.columns)
}

fn create_view_plan(view ViewDefinition, params map[string]Value, mut conn Connection) !RelationPlan {
	key := view.name.id()
	if key in conn.view_expansion {
		return sqlstate_42601('recursive view: ${view.name}')
	}
	mut expansion := conn.view_expansion.clone()
	expansion << key
	original := *conn
	mut scoped := &Connection{
		...original
		current_schema:      view.definition_schema
		view_expansion:      expansion
		builtin_view_scope:  view.builtin
		common_tables:       map[string]BoundCommonTable{}
		strict_column_scope: true
	}
	prepared := scoped.prepare_with_identifiers(view.query, view.pg_identifiers)!
	query := prepared.stmt
	if query !is QueryExpression {
		return sqlstate_42601('invalid stored view query: ${view.name}')
	}
	mut subplan := create_query_expression_plan(query, map[string]Value{}, mut scoped, Correlation{})!
	bind_view_projection(view, mut subplan)!
	source := subplan.columns()
	if !view.builtin && source.len != view.columns.len {
		return sqlstate_42601('view query output changed: ${view.name}')
	}

	mut columns := []Column{cap: source.len}
	for i, column in source {
		label := if view.builtin { column.name.sub_entity_name } else { view.columns[i] }
		typ := if oid := view.wire_types[label.to_lower()] {
			Type{ ...column.typ, pg_oid: oid, pg_catalog_label: true }
		} else {
			column.typ
		}
		columns << Column{
			name:     Identifier{
				...view.name
				sub_entity_name: label
			}
			typ:      typ
			not_null: column.not_null
		}
	}
	table := Table{
		name:    view.name
		columns: columns
	}
	mut plan := Plan{}
	plan.subplans[key] = subplan
	plan.operations << TableOperation{
		table_name:          view.name
		table_is_subplan:    true
		table:               table
		params:              params
		conn:                conn
		subplans:            plan.subplans
		view_source_columns: source.map(it.name.sub_entity_name)
	}
	return RelationPlan{ plan: plan, table: table }
}

// Freeze wildcard projections at definition time. Added columns should not
// alter the contract exposed to callers of a persisted view.
fn bind_view_projection(view ViewDefinition, mut plan Plan) ! {
	columns := plan.columns()
	ids := columns.map(it.name.id())
	if view.projection_ids.len == 0 || ids == view.projection_ids {
		return
	}
	mut index := plan.operations.len - 1
	for index >= 0 && (plan.operations[index] is OrderOperation || plan.operations[index] is LimitOperation) {
		index--
	}
	if index < 0 {
		return sqlstate_42601('view query output changed: ${view.name}')
	}
	last := plan.operations[index]
	if last !is ExprOperation {
		return sqlstate_42601('view query output changed: ${view.name}')
	}
	mut expressions := []DerivedColumn{cap: view.projection_ids.len}
	mut projected := []Column{cap: view.projection_ids.len}
	for key in view.projection_ids {
		position := ids.index(key)
		if position < 0 {
			return sqlstate_42703(key)
		}
		expressions << last.exprs[position]
		projected << columns[position]
	}
	plan.operations[index] = ExprOperation{
		...last
		exprs:   expressions
		columns: projected
	}
	for i in index + 1 .. plan.operations.len {
		operation := plan.operations[i]
		match operation {
			OrderOperation { plan.operations[i] = &OrderOperation{...operation, columns: projected} }
			LimitOperation { plan.operations[i] = &LimitOperation{...operation, columns: projected} }
			else {}
		}
	}
}

// Compile the predicates and projections without executing the catalog query.
fn (plan Plan) validate_view_query() ! {
	for _, subplan in plan.subplans {
		subplan.validate_view_query()!
	}
	for operation in plan.operations {
		match operation {
			WhereOperation {
				mut compiler := Compiler{ conn: operation.conn, params: operation.params, tables: operation.tables }
				_ = operation.condition.compile(mut compiler)!
			}
			JoinOperation {
				if condition := operation.specification {
					mut compiler := Compiler{ conn: operation.conn, params: operation.params, tables: operation.tables }
					_ = condition.compile(mut compiler)!
				}
			}
			OrderOperation {
				mut compiler := Compiler{ conn: operation.conn, params: operation.params, tables: operation.tables }
				for spec in operation.order {
					_ = spec.key_expr().compile(mut compiler)!
				}
			}
			ExprOperation {
				_ = operation.compile_projections()!
			}
			SetOperation {
				operation.left.validate_view_query()!
				operation.right.validate_view_query()!
			}
			else {}
		}
	}
}
