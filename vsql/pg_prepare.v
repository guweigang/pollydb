module vsql

// use_pg_ordering selects PostgreSQL's default NULL placement for ORDER BY.
pub fn (mut conn Connection) use_pg_ordering() {
	conn.pg_sort_order = true
}

// use_pg_identifiers selects PostgreSQL identifier rules on this SQL session.
pub fn (mut conn Connection) use_pg_identifiers() {
	conn.pg_identifiers = true
}

fn pg_parameter_name(position int) string {
	return '__polly_pg_${position}'
}

// prepare_pg parses a statement with PostgreSQL-style positional parameters.
pub fn (mut conn Connection) prepare_pg(statement string) !(PreparedStmt, int) {
	return conn.prepare_cached(statement, true, true)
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
		ShowVariableStatement {
			return stmt.describe()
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
		scoped_table, _ := returning_scope_table(table, selection)
		operation := new_expr_operation(mut p.c, p.combined_params(params), selection, {
			scoped_table.name.id(): scoped_table
		})!
		return []Column(operation.columns())
	}
	return []
}

pub fn (p PreparedStmt) pg_row_command_tag(count int) string {
	return match p.stmt {
		InsertStatement { 'INSERT 0 ${count}' }
		SecurityStatement { 'CREATE TOKEN' }
		ShowVariableStatement { 'SHOW' }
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

pub fn (p PreparedStmt) pg_begin_tag() string {
	if p.stmt is StartTransactionStatement {
		return if p.stmt.start_keyword { 'START TRANSACTION' } else { 'BEGIN' }
	}
	return ''
}

pub fn (p PreparedStmt) pg_transaction_command() PgTransactionCommand {
	return match p.stmt {
		StartTransactionStatement { .begin }
		CommitStatement { .commit }
		RollbackStatement { .rollback }
		SavepointStatement { .savepoint }
		CreateDatabaseStatement, SecurityStatement, SetTransactionStatement, ShowVariableStatement { .standalone }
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

pub fn (p PreparedStmt) pg_is_read_only_query() bool {
	stmt := p.stmt
	return stmt is QueryExpression && !stmt.has_modifying_cte() && stmt.lock.mode == .none
}

pub fn (mut conn Connection) set_pg_row_lock_wait(enabled bool, elapsed_ms i64) {
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		if mut backend is NonBlockingRowLockBackend {
			backend.set_nonblocking_row_lock_wait(enabled, elapsed_ms)
		}
	}
}

pub fn (mut conn Connection) pg_last_yielded_row_lock_key() string {
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		if mut backend is NonBlockingRowLockBackend {
			return backend.last_yielded_row_lock_key()
		}
	}
	return ''
}

pub fn (mut conn Connection) pg_take_released_row_lock_keys() []string {
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		if mut backend is NonBlockingRowLockBackend {
			return backend.take_released_row_lock_keys()
		}
	}
	return []string{}
}

pub fn (mut conn Connection) abort_pg_transaction() {
	conn.transaction_aborted()
}

struct PgTypeInference {
mut:
	unresolved map[string]bool
	context_required map[string]bool
	hints      map[string]Type
}

fn (conn &Connection) require_pg_parameter_context(name string) {
	if mut inference := conn.pg_inference {
		if name in inference.unresolved {
			inference.context_required[name] = true
		}
	}
}

fn (conn &Connection) pg_parameter_unresolved(name string) bool {
	if inference := conn.pg_inference {
		return name in inference.unresolved
	}
	return false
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
	if missing.len == 0 {
		return types
	}
	p.c.pg_inference = inference
	defer {
		p.c.pg_inference = none
	}
	params := pg_parameters(values)
	match p.stmt {
		InsertStatement {
			p.infer_pg_insert_types(p.stmt, p.combined_params(params))!
		}
		UpdateStatementSearched {
			p.infer_pg_write_types(p.stmt.table_name, p.stmt.where, p.stmt.set,
				p.combined_params(params))!
		}
		DeleteStatementSearched {
			p.infer_pg_write_types(p.stmt.table_name, p.stmt.where, map[string]UpdateSource{},
				p.combined_params(params))!
		}
		QueryExpression {
			combined := p.combined_params(params)
			for cte in p.stmt.common {
				if write_stmt := cte.write_stmt {
					match write_stmt {
						InsertStatement {
							p.infer_pg_insert_types(write_stmt, combined)!
						}
						UpdateStatementSearched {
							p.infer_pg_write_types(write_stmt.table_name, write_stmt.where,
								write_stmt.set, combined)!
						}
						DeleteStatementSearched {
							p.infer_pg_write_types(write_stmt.table_name, write_stmt.where,
								map[string]UpdateSource{}, combined)!
						}
						else {}
					}
				}
			}
		}
		else {}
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
			name := pg_parameter_name(i + 1)
			if typ := inference.hints[name] {
				types[i] = typ
			} else if name in inference.context_required {
				return error_with_code('could not determine data type of parameter $${i + 1}',
					sqlstate_to_int('42P18'))
			}
		}
	}
	return types
}

fn (mut p PreparedStmt) infer_pg_write_types(target Identifier, predicate ?BooleanValueExpression, assignments map[string]UpdateSource, params map[string]Value) ! {
	name := p.c.resolve_table_identifier(target, false)!
	catalog := p.c.catalogs[name.catalog_name] or { return sqlstate_3d000(name.catalog_name) }
	table := catalog.lookup_table(name)!
	mut compiler := Compiler{
		conn:   p.c
		params: params
		tables: {table.name.id(): table}
	}
	if condition := predicate {
		compile_write_predicate(condition, 'WHERE', mut compiler)!
	}
	for column_name, expression in assignments {
		column := p.c.pg_resolve_column(table, column_name)!
		compile_write_assignment(column, expression, map[string]Value{}, mut compiler)!
	}
}

fn (mut p PreparedStmt) infer_pg_insert_types(stmt InsertStatement, params map[string]Value) ! {
	name := p.c.resolve_table_identifier(stmt.table_name, false)!
	catalog := p.c.catalogs[name.catalog_name] or { return sqlstate_3d000(name.catalog_name) }
	table := catalog.lookup_table(name)!
	if conflict := stmt.conflict {
		if conflict.do_update {
			conflict.compile_update(table, map[string]Value{}, params, mut p.c)!
		}
	}
	columns := if stmt.columns.len == 0 { table.columns.map(it.name) } else { stmt.columns }
	if query := stmt.query {
		mut plan := create_query_expression_plan(query, params, mut p.c, Correlation{})!
		last := plan.operations.last()
		if last is ExprOperation {
			projections := last.compile_projections()!
			if projections.len != columns.len {
				return sqlstate_42601('INSERT query does not match target columns')
			}
			for i, projection in projections {
				target := p.c.pg_resolve_column(table, columns[i].sub_entity_name)!
				p.c.hint_pg_parameter_type(projection.expr.parameter_name, target.typ)!
			}
		}
		return
	}

	for constructor in stmt.values {
		values := insert_constructor_values(constructor)
		if values.len != columns.len {
			return sqlstate_42601('INSERT values do not match target columns')
		}
		for i, value in values {
			if value is DefaultSpecification {
				continue
			}
		target := p.c.pg_resolve_column(table, columns[i].sub_entity_name)!
			mut compiler := Compiler{ conn: p.c, params: params, null_type: target.typ }
			compiled := value.compile(mut compiler)!
			p.c.hint_pg_parameter(compiled.parameter_name, target.typ.typ)!
		}
	}
}
