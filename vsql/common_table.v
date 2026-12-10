module vsql

struct CommonTableExpression {
	name    Identifier
	aliases []Identifier
	query   &QueryExpression
}

struct BoundCommonTable {
	plan  Plan
	alias Correlation
}

struct RelationPlan {
	plan  Plan
	table Table
}

struct RelationAliasOperation {
	source_names []Identifier
	table        Table
mut:
	subplan Plan
}

fn aliased_query_plan(source Plan, alias Correlation, condition ?BooleanValueExpression, params map[string]Value, mut conn Connection) !RelationPlan {
	original := source.columns()
	if alias.columns.len > original.len {
		return sqlstate_42601('relation has fewer columns than its alias list')
	}
	name := Identifier{ entity_name: alias.name.sub_entity_name }
	mut columns := []Column{cap: original.len}
	for i, column in original {
		label := if i < alias.columns.len {
			alias.columns[i].sub_entity_name
		} else {
			column.name.sub_entity_name
		}
		columns << Column{ ...column, name: Identifier{ ...name, sub_entity_name: label } }
	}
	table := Table{ name: name, columns: columns }
	mut plan := Plan{}
	plan.operations << RelationAliasOperation{
		source_names: original.map(it.name)
		table:        table
		subplan:      source
	}
	if where := condition {
		plan.operations << new_where_operation(where, params, conn, columns, {
			name.id(): table
		})
	}
	return RelationPlan{ plan: plan, table: table }
}

fn (operation RelationAliasOperation) str() string {
	return 'RELATION ${operation.table.name} (${operation.table.columns})\n  ${operation.subplan.str().replace('\n', '\n  ')}'
}

fn (operation RelationAliasOperation) columns() Columns {
	return operation.table.columns
}

fn (mut operation RelationAliasOperation) execute(_ []Row) ![]Row {
	rows := operation.subplan.execute([]Row{})!
	mut result := []Row{cap: rows.len}
	for row in rows {
		mut fields := map[string]Value{}
		for i, name in operation.source_names {
			value := row.data[name.id()] or { row.data[name.sub_entity_name] }
			fields[operation.table.columns[i].name.id()] = value
		}
		result << Row{ id: row.id, data: fields }
	}
	return result
}
