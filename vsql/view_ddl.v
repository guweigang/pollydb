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
}

struct CreateViewStatement {
	name    Identifier
	query   QueryExpression
	columns []Identifier
mut:
	source string
}

struct DropViewStatement {
	name    Identifier
	cascade bool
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
	name := conn.resolve_schema_identifier(stmt.name)!
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		if _ := catalog.lookup_table(name) {
			return sqlstate_42p07(name.str())
		}
		if _ := backend.lookup_view(name) {
			return sqlstate_42p07(name.str())
		}

		params := map[string]Value{}
		original := *conn
		mut scoped := &Connection{
			...original
			strict_column_scope: true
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
		mut references := []Identifier{}
		collect_view_query_references(stmt.query, conn, mut references)!
		backend.create_view(ViewDefinition{
			name:              name
			definition_schema: conn.current_schema
			query:             stmt.source
			columns:           columns
			projection_ids:    plan.columns().map(it.name.id())
			references:        references
		})!
		return new_result_msg('CREATE VIEW 1', elapsed_parse, timer.elapsed())
	}
	return error_with_code('view DDL requires an external storage backend', sqlstate_to_int('0A000'))
}

fn (stmt DropViewStatement) execute(mut conn Connection, elapsed_parse time.Duration) !Result {
	timer := start_timer()
	name := conn.resolve_schema_identifier(stmt.name)!
	mut catalog := conn.catalog()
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
		collect_view_query_scope(*table.query, conn, common, mut references)!
		common[table.name.sub_entity_name] = true
	}
	if query.body is QuerySpecification {
		collect_view_table_references(*query.body.table_expression.from_clause, conn, common, mut references)!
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
							else { return sqlstate_42601('view table function source must be a string literal') }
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

fn (catalog CatalogConnection) lookup_view(name Identifier) ?ViewDefinition {
	if backend := catalog.backend {
		return backend.lookup_view(name)
	}
	return none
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
		common_tables:       map[string]BoundCommonTable{}
		strict_column_scope: true
	}
	prepared := scoped.prepare(view.query)!
	query := prepared.stmt
	if query !is QueryExpression {
		return sqlstate_42601('invalid stored view query: ${view.name}')
	}
	mut subplan := create_query_expression_plan(query, map[string]Value{}, mut scoped, Correlation{})!
	bind_view_projection(view, mut subplan)!
	source := subplan.columns()
	if source.len != view.columns.len {
		return sqlstate_42601('view query output changed: ${view.name}')
	}

	mut columns := []Column{cap: source.len}
	for i, column in source {
		columns << Column{
			name:     Identifier{
				...view.name
				sub_entity_name: view.columns[i]
			}
			typ:      column.typ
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
	last := plan.operations.last()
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
	plan.operations[plan.operations.len - 1] = ExprOperation{
		...last
		exprs:   expressions
		columns: projected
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
				mut compiler := Compiler{ conn: operation.conn, params: operation.params, tables: operation.tables }
				_ = operation.specification.compile(mut compiler)!
			}
			OrderOperation {
				mut compiler := Compiler{ conn: operation.conn, params: operation.params, tables: operation.tables }
				for spec in operation.order {
					_ = spec.expr.compile(mut compiler)!
				}
			}
			ExprOperation {
				_ = operation.compile_projections()!
			}
			else {}
		}
	}
}
