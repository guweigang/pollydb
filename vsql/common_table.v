module vsql

struct CommonTableExpression {
	name       Identifier
	aliases    []Identifier
	query      ?&QueryExpression
	write_stmt ?Stmt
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

@[heap]
struct MaterializedCteState {
	stmt    Stmt
	params  map[string]Value
	columns Columns
mut:
	conn     &Connection
	executed bool
	rows     []Row
}

fn (mut state MaterializedCteState) ensure_executed() ![]Row {
	if state.executed {
		return state.rows
	}
	res := execute_cte_write_stmt(state.stmt, state.params, mut state.conn)!
	state.rows = res.rows
	state.executed = true
	return state.rows
}

struct MaterializedCteOperation {
mut:
	state &MaterializedCteState
}

fn (o MaterializedCteOperation) str() string {
	return 'MODIFYING CTE (${o.state.columns})'
}

fn (o MaterializedCteOperation) columns() Columns {
	return o.state.columns
}

fn (mut o MaterializedCteOperation) execute(_ []Row) ![]Row {
	return o.state.ensure_executed()
}

fn describe_cte_write_columns(stmt Stmt, params map[string]Value, mut conn Connection) !Columns {
	mut prepared := PreparedStmt{
		stmt: stmt
		c:    conn
	}
	return match stmt {
		InsertStatement {
			prepared.describe_returning(stmt.table_name, Identifier{}, stmt.returning, params)!
		}
		UpdateStatementSearched {
			prepared.describe_returning(stmt.table_name, Identifier{}, stmt.returning, params)!
		}
		DeleteStatementSearched {
			prepared.describe_returning(stmt.table_name, Identifier{}, stmt.returning, params)!
		}
		else {
			sqlstate_42601('unsupported statement in WITH clause')
		}
	}
}

fn execute_cte_write_stmt(stmt Stmt, params map[string]Value, mut conn Connection) !Result {
	return match stmt {
		InsertStatement { stmt.execute(mut conn, params, 0) }
		UpdateStatementSearched { stmt.execute(mut conn, params, 0) }
		DeleteStatementSearched { stmt.execute(mut conn, params, 0) }
		else { sqlstate_42601('unsupported statement in WITH clause') }
	}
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
