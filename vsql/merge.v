module vsql

import time

enum MergeKind {
	matched
	missing_target
	missing_source
}

enum MergeAction {
	nothing
	insert
	update
	delete
}

struct MergeClause {
	kind        MergeKind
	action      MergeAction
	condition   ?BooleanValueExpression
	assignments map[string]UpdateSource
	columns     []Identifier
	values      []ContextuallyTypedRowValueConstructorElement
}

struct MergeStatement {
	target    Identifier
	alias     Identifier
	source    TablePrimary
	condition BooleanValueExpression
	clauses   []MergeClause
	returning ?SelectList
}

struct MergeRule {
	kind     MergeKind
	action   MergeAction
	filter   ?CompileResult
	values   []WriteAssignment
	defaults map[string]Value
}

fn (stmt MergeStatement) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	timer := start_timer()
	target_name := conn.resolve_table_identifier(stmt.target, false)!
	mut catalog := conn.catalogs[target_name.catalog_name] or { return sqlstate_3d000(target_name.catalog_name) }
	mut backend := catalog.backend or {
		return error_with_code('MERGE requires an external storage backend', sqlstate_to_int('0A000'))
	}
	target := catalog.lookup_table(target_name)!
	bound_target := if stmt.alias.sub_entity_name == '' {
		target
	} else {
		target.with_relation_name(Identifier{ entity_name: stmt.alias.sub_entity_name })
	}

	original := *conn
	mut scoped := &Connection{
		...original
		strict_column_scope: true
	}
	relation := merge_source_plan(stmt.source, params, mut scoped)!
	mut source_plan := relation.plan
	source := relation.table
	if bound_target.name.id() == source.name.id()
		|| (bound_target.name.entity_name != '' && bound_target.name.entity_name == source.name.entity_name) {
		return sqlstate_42601('MERGE target and source need distinct relation names')
	}
	mut compiler := Compiler{
		conn:   scoped
		params: params
		tables: {
			bound_target.name.id(): bound_target
			source.name.id():       source
		}
	}
	on := compile_write_predicate(stmt.condition, 'MERGE ON', mut compiler)!
	defaults := catalog.write_defaults(target, conn)!
	rules := compile_merge_rules(stmt.clauses, bound_target, source, defaults, params, scoped)!
	source_rows := source_plan.read_source_values(params, mut scoped)!

	mut cursor := backend.open_scan(target, ScanRequest{})!
	mut targets := []BackendRow{}
	mut target_rows := []Row{}
	for {
		row, found := cursor.next()!
		if !found {
			break
		}
		targets << row
		target_rows << row.sql_row(bound_target)!
	}
	changes := collect_merge_changes(on, rules, source, source_rows, targets, target_rows,
		params, mut scoped)!
	return catalog.change_result_scoped(target, bound_target, changes, stmt.returning,
		'MERGE ${changes.len}', params, mut scoped, elapsed_parse, timer)
}

fn merge_source_plan(source TablePrimary, params map[string]Value, mut conn Connection) !RelationPlan {
	plan, relation_name := match source.body {
		Identifier {
			result := create_select_plan_without_join(none, TablePrimary{ body: source.body },
				params, mut conn, true)!
			result.plan, result.table.name
		}
		RoutineInvocation, SnapshotTableReference {
			result := create_select_plan_without_join(none, source, params, mut conn, true)!
			result.plan, result.table.name
		}
		QueryExpression {
			scan := create_query_expression_plan(source.body, params, mut conn, Correlation{})!
			scan, Identifier{ entity_name: '$MERGE_SOURCE' }
		}
	}
	name := if source.correlation.name.sub_entity_name != '' {
		Identifier{ entity_name: source.correlation.name.sub_entity_name }
	} else {
		relation_name
	}
	original_columns := plan.columns()
	aliases := source.correlation.columns
	if aliases.len > original_columns.len {
		return sqlstate_42601('MERGE source has fewer columns than its alias list')
	}
	mut columns := []Column{cap: original_columns.len}
	mut seen := map[string]bool{}
	for i, original in original_columns {
		label := if i < aliases.len {
			aliases[i].sub_entity_name
		} else {
			original.name.sub_entity_name
		}
		if label == '' || label in seen {
			return sqlstate_42601('MERGE source needs distinct column names: ${label}')
		}
		seen[label] = true
		columns << Column{
			...original
			name: Identifier{ ...name, sub_entity_name: label }
		}
	}
	return RelationPlan{ plan: plan, table: Table{ name: name, columns: columns } }
}

fn compile_merge_rules(clauses []MergeClause, target Table, source Table, defaults map[string]Value, params map[string]Value, conn &Connection) ![]MergeRule {
	mut covered := map[MergeKind]bool{}
	mut rules := []MergeRule{cap: clauses.len}
	for clause in clauses {
		if clause.kind in covered {
			return sqlstate_42601('unreachable MERGE clause after an unconditional clause')
		}
		if clause.condition == none {
			covered[clause.kind] = true
		}
		mut tables := map[string]Table{}
		if clause.kind != .missing_target {
			tables[target.name.id()] = target
		}
		if clause.kind != .missing_source {
			tables[source.name.id()] = source
		}
		mut compiler := Compiler{
			conn:   conn
			params: params
			tables: tables
		}
		filter := if condition := clause.condition {
			?CompileResult(compile_write_predicate(condition, 'MERGE WHEN', mut compiler)!)
		} else {
			?CompileResult(none)
		}
		values := match clause.action {
			.update {
				compile_write_assignments(target, clause.assignments, defaults, mut compiler)!
			}
			.insert { compile_merge_insert(target, clause, defaults, mut compiler)! }
			else { []WriteAssignment{} }
		}
		rules << MergeRule{
			kind:     clause.kind
			action:   clause.action
			filter:   filter
			values:   values
			defaults: if clause.action == .insert { defaults } else { map[string]Value{} }
		}
	}
	return rules
}

fn compile_merge_insert(target Table, clause MergeClause, defaults map[string]Value, mut compiler Compiler) ![]WriteAssignment {
	columns := if clause.columns.len == 0 {
		target.columns.map(it.name)
	} else {
		clause.columns
	}
	if columns.len != clause.values.len {
		return sqlstate_42601('MERGE INSERT has ${columns.len} columns and ${clause.values.len} values')
	}
	mut seen := map[string]bool{}
	mut values := []WriteAssignment{cap: columns.len}
	for i, name in columns {
		if name.sub_entity_name in seen {
			return sqlstate_42601('duplicate MERGE INSERT column: ${name}')
		}
		seen[name.sub_entity_name] = true
		column := target.column(name.sub_entity_name)!
		input := clause.values[i]
		expression := match input {
			ValueExpression { UpdateSource(input) }
			NullSpecification { UpdateSource(input) }
			DefaultSpecification { UpdateSource(input) }
		}
		values << compile_write_assignment(column, expression, defaults, mut compiler)!
	}
	return values
}

fn collect_merge_changes(on CompileResult, rules []MergeRule, source Table, source_rows [][]Value, targets []BackendRow, target_rows []Row, params map[string]Value, mut conn Connection) ![]RowChange {
	mut changes := []RowChange{}
	mut matched := []bool{len: targets.len}
	mut changed := []bool{len: targets.len}
	for values in source_rows {
		mut source_row := Row{}
		for i, column in source.columns {
			source_row.data[column.name.id()] = values[i]
		}
		mut found := false
		mut pair := Row{ data: source_row.data.clone() }
		for i, target in target_rows {
			for key, value in target.data {
				pair.data[key] = value
			}
			if !is_true_predicate(on.run(mut conn, pair, params)!)! {
				continue
			}
			found = true
			matched[i] = true
			rule := choose_merge_rule(rules, .matched, pair, params, mut conn)!
			if rule.action != .nothing {
				if changed[i] {
					return error_with_code('MERGE cannot affect the same target row twice', sqlstate_to_int('21000'))
				}
				changed[i] = true
				changes << rule.row_change(pair, targets[i], params, mut conn)!
			}
		}
		if !found {
			rule := choose_merge_rule(rules, .missing_target, source_row, params, mut conn)!
			if rule.action != .nothing {
				changes << rule.row_change(source_row, BackendRow{}, params, mut conn)!
			}
		}
	}
	for i, target in targets {
		if !matched[i] {
			rule := choose_merge_rule(rules, .missing_source, target_rows[i], params, mut conn)!
			if rule.action != .nothing {
				changes << rule.row_change(target_rows[i], target, params, mut conn)!
			}
		}
	}
	return changes
}

fn choose_merge_rule(rules []MergeRule, kind MergeKind, row Row, params map[string]Value, mut conn Connection) !MergeRule {
	for rule in rules {
		if rule.kind != kind {
			continue
		}
		if filter := rule.filter {
			if !is_true_predicate(filter.run(mut conn, row, params)!)! {
				continue
			}
		}
		return rule
	}
	return MergeRule{}
}

fn (rule MergeRule) row_change(row Row, target BackendRow, params map[string]Value, mut conn Connection) !RowChange {
	if rule.action == .delete {
		return RowChange{.delete, target}
	}
	base := if rule.action == .insert { rule.defaults } else { target.values }
	values := evaluate_write_assignments(rule.values, row, base, params, mut conn)!
	return RowChange{
		kind: if rule.action == .insert { .insert } else { .update }
		row:  BackendRow{ key: target.key, values: values }
	}
}
