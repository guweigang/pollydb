module vsql

// use_pg_ordering selects PostgreSQL's default NULL placement for ORDER BY.
pub fn (mut conn Connection) use_pg_ordering() {
	conn.pg_sort_order = true
}

fn pg_parameter_name(position int) string {
	return '__polly_pg_${position}'
}

// prepare_pg parses a statement with PostgreSQL-style positional parameters.
pub fn (mut conn Connection) prepare_pg(statement string) !(PreparedStmt, int) {
	tokens, count := tokenize_sql(statement, true)!
	return conn.prepare_tokens(tokens, statement)!, count
}

pub fn pg_parameters(values []Value) map[string]Value {
	mut params := map[string]Value{}
	for index, value in values {
		params[pg_parameter_name(index + 1)] = value
	}
	return params
}

// describe_query plans a query to get its output columns without executing it.
pub fn (mut p PreparedStmt) describe_query(params map[string]Value) ![]Column {
	p.c.authorize_access(SqlAccess{ operation: 'describe' })!
	stmt := p.stmt
	if stmt is QueryExpression {
		mut catalog := p.c.catalog()
		if mut backend := catalog.backend {
			owns_snapshot := catalog.backend_state == .not_active
			if owns_snapshot {
				backend.begin_read()!
			}
			defer {
				if owns_snapshot {
					backend.rollback()
				}
			}
			plan := create_query_expression_plan(stmt, p.combined_params(params), mut p.c, Correlation{})!
			return []Column(plan.columns())
		}
		plan := create_query_expression_plan(stmt, p.combined_params(params), mut p.c, Correlation{})!
		return []Column(plan.columns())
	}
	match stmt {
		SecurityStatement {
			return if stmt.command.action == .create_token {
				[token_result_column()]
			} else {
				[]Column{}
			}
		}
		InsertStatement {
			return p.describe_returning(stmt.table_name, Identifier{}, stmt.returning, params)
		}
		UpdateStatementSearched {
			return p.describe_returning(stmt.table_name, Identifier{}, stmt.returning, params)
		}
		DeleteStatementSearched {
			return p.describe_returning(stmt.table_name, Identifier{}, stmt.returning, params)
		}
		MergeStatement {
			return p.describe_returning(stmt.target, stmt.alias, stmt.returning, params)
		}
		else { return [] }
	}
}

fn (mut p PreparedStmt) describe_returning(name Identifier, alias Identifier, projection ?SelectList, params map[string]Value) ![]Column {
	if selection := projection {
		identifier := p.c.resolve_table_identifier(name, false)!
		catalog := p.c.catalogs[identifier.catalog_name] or { return sqlstate_3d000(identifier.catalog_name) }
		mut table := catalog.lookup_table(identifier)!
		if alias.sub_entity_name != '' {
			table = table.with_relation_name(Identifier{ entity_name: alias.sub_entity_name })
		}
		operation := new_expr_operation(mut p.c, p.combined_params(params), selection, {
			table.name.id(): table
		})!
		return []Column(operation.columns())
	}
	return []
}

pub fn (p PreparedStmt) pg_row_command_tag(count int) string {
	return match p.stmt {
		InsertStatement { 'INSERT 0 ${count}' }
		SecurityStatement { 'CREATE TOKEN' }
		UpdateStatementSearched { 'UPDATE ${count}' }
		DeleteStatementSearched { 'DELETE ${count}' }
		MergeStatement { 'MERGE ${count}' }
		else { 'SELECT ${count}' }
	}
}

// pg_transaction_status reports PostgreSQL's ReadyForQuery status byte.
pub fn (mut conn Connection) pg_transaction_status() u8 {
	catalog := conn.catalog()
	state := if catalog.backend == none {
		catalog.storage.transaction_state
	} else {
		catalog.backend_state
	}
	return match state {
		.not_active { `I` }
		.active { `T` }
		.aborted { `E` }
	}
}

pub enum PgTransactionCommand {
	ordinary
	begin
	commit
	rollback
	standalone
	savepoint
}

pub fn (p PreparedStmt) pg_transaction_command() PgTransactionCommand {
	return match p.stmt {
		StartTransactionStatement { .begin }
		CommitStatement { .commit }
		RollbackStatement { .rollback }
		SavepointStatement { .savepoint }
		CreateDatabaseStatement, SecurityStatement { .standalone }
		BranchStatement {
			if p.stmt.change.action == .switch_branch { .standalone } else { .ordinary }
		}
		else { .ordinary }
	}
}

pub fn (p PreparedStmt) has_commit_message() bool {
	stmt := p.stmt
	return stmt is CommitStatement && stmt.message != none
}

pub fn (mut conn Connection) abort_pg_transaction() {
	conn.transaction_aborted()
}

struct PgTypeInference {
mut:
	unresolved map[string]bool
	hints      map[string]Type
}

fn (conn &Connection) hint_pg_parameter(name string, typ SQLType) ! {
	conn.hint_pg_parameter_type(name, Type{typ: typ})!
}

fn (conn &Connection) hint_pg_parameter_type(name string, typ Type) ! {
	if mut inference := conn.pg_inference {
		if name in inference.unresolved {
			if previous := inference.hints[name] {
				if previous.typ != typ.typ {
					return error_with_code('inconsistent types deduced for PostgreSQL parameter',
						sqlstate_to_int('42P08'))
				}
				if typ.pg_oid == 0 {
					return
				}
			}
			inference.hints[name] = typ
		}
	}
}

// infer_pg_parameter_types gathers contextual types during planning without executing SQL.
pub fn (mut p PreparedStmt) infer_pg_parameter_types(values []Value, missing []bool) !map[int]SQLType {
	mut types := map[int]SQLType{}
	for index, typ in p.infer_pg_parameter_wire_types(values, missing)! {
		types[index] = typ.typ
	}
	return types
}

// infer_pg_parameter_wire_types preserves explicit wire types such as PostgreSQL TEXT.
pub fn (mut p PreparedStmt) infer_pg_parameter_wire_types(values []Value, missing []bool) !map[int]Type {
	mut inference := &PgTypeInference{}
	for i, unknown in missing {
		if unknown {
			inference.unresolved[pg_parameter_name(i + 1)] = true
		}
	}
	mut types := map[int]Type{}
	if inference.unresolved.len == 0 {
		return types
	}
	p.c.pg_inference = inference
	defer {
		p.c.pg_inference = none
	}
	params := pg_parameters(values)
	if p.stmt is InsertStatement {
		p.infer_pg_insert_types(p.stmt, p.combined_params(params))!
	}
	if p.stmt is BranchStatement {
		for name in [p.stmt.source_commit.parameter, p.stmt.target_commit.parameter,
			p.stmt.argument.parameter] {
			if name != '' {
				p.c.hint_pg_parameter(name, .is_varchar)!
			}
		}
	}
	if p.stmt is CommitStatement {
		if message := p.stmt.message {
			p.c.hint_pg_parameter(message.parameter, .is_varchar)!
		}
	}
	if p.stmt is SecurityStatement {
		p.c.hint_pg_parameter(p.stmt.value.parameter, .is_varchar)!
	}
	p.describe_query(params)!
	for i, unknown in missing {
		if unknown {
			if typ := inference.hints[pg_parameter_name(i + 1)] {
				types[i] = typ
			}
		}
	}
	return types
}

fn (mut p PreparedStmt) infer_pg_insert_types(stmt InsertStatement, params map[string]Value) ! {
	if stmt.values.len == 0 {
		return
	}
	name := p.c.resolve_table_identifier(stmt.table_name, false)!
	catalog := p.c.catalogs[name.catalog_name] or { return sqlstate_3d000(name.catalog_name) }
	table := catalog.lookup_table(name)!
	columns := if stmt.columns.len == 0 { table.columns.map(it.name) } else { stmt.columns }

	for constructor in stmt.values {
		values := insert_constructor_values(constructor)
		if values.len != columns.len {
			return sqlstate_42601('INSERT values do not match target columns')
		}
		for i, value in values {
			if value is DefaultSpecification {
				continue
			}
			target := table.column(columns[i].sub_entity_name)!
			mut compiler := Compiler{ conn: p.c, params: params, null_type: target.typ }
			compiled := value.compile(mut compiler)!
			p.c.hint_pg_parameter(compiled.parameter_name, target.typ.typ)!
		}
	}
}
