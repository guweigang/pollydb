module vsql

import time

// Backend is the storage contract for a connection backed by an existing
// database. begin pins a writable transaction. begin_read pins the snapshot
// used by an autocommitted query. apply stages a statement atomically.
pub interface Backend {
	tables() ![]Table
	schema_names() ![]string
	sequences(schema string) ![]Sequence
	lookup_view(name Identifier) ?ViewDefinition
	write_defaults(table Table, clock time.Time, offset i16) !map[string]Value
mut:
	describe_table_function(request TableFunctionRequest) !TableFunctionPlan
	open_table_function(request TableFunctionRequest) !ScanCursor
	begin() !
	begin_read() !
	create_savepoint()
	restore_savepoint(index int)
	discard_savepoints(index int)
	create_schema(name string) !
	drop_schema(name string, cascade bool) !
	create_sequence(sequence Sequence) !
	sequence_for_alter(name Identifier) !Sequence
	alter_sequence(sequence Sequence) !
	drop_sequence(name Identifier) !
	next_sequence_value(name Identifier) !i64
	create_table(table Table) !
	drop_table(table Table) !
	alter_table_add_constraint(table Table, constraint TableConstraint) !
	alter_table_drop_constraint(table Table, name string, cascade bool) !
	alter_table_rename(table Table, name Identifier) !
	alter_table_add_column(table Table, column Column, value ColumnDefault, now time.Time, offset i16) !
	alter_table_set_default(table Table, column string, value ColumnDefault) !
	alter_table_set_type(table Table, column Column, expression string, clock time.Time, offset i16, pg_identifiers bool) !
	alter_table_drop_column(table Table, column string, cascade bool) !
	alter_table_rename_column(table Table, column string, name string) !
	alter_table_set_nullable(table Table, column string, nullable bool) !
	create_index(table Table, name Identifier, columns []Column) !
	drop_index(name Identifier) !
	create_view(view ViewDefinition) !
	replace_view(view ViewDefinition) !
	view_dependents(name Identifier) []Identifier
	drop_view(name Identifier, cascade bool) !
	describe_scan(table Table, request ScanRequest) !string
	open_scan(table Table, request ScanRequest) !ScanCursor
	conflict_constraint_columns(table Table, name string) ![]string
	resolve_insert_conflicts(table Table, changes []RowChange, target []string, update ?ConflictUpdate) ![]RowChange
	apply(table Table, changes []RowChange, return_rows bool) ![]BackendRow
	commit() !
	rollback()
}

// ScanCursor is consumed while the statement's storage snapshot is active.
pub interface ScanCursor {
mut:
	next() !(BackendRow, bool)
}

pub struct ScanRequest {
pub:
	// Required SQL columns, including rechecks and sort keys. Empty means all.
	columns []string
	equality   ?ScanEquality
	equalities []ScanEquality
	ranges []ScanRange
	order []ScanOrder
	ordered_plan ?OrderedScanChoice
	// Suggested first batch size including OFFSET. Never caps candidates.
	batch_hint int
	selector   ?ScanSelector
	// Zero lets the backend return every matching row.
	limit int
}

// ScanEquality is an optional candidate constraint. The SQL plan still checks
// the predicate after the scan, and backends may fall back to a complete scan.
pub struct ScanEquality {
pub:
	column string
	value  Value
}

pub struct ScanRange {
pub:
	column string
	op string
	value Value
}

// ScanSelector is a candidate restriction. SQL still evaluates its predicate.
pub struct ScanSelector {
pub:
	column   string
	selector string
	value    Value
	prefix   bool
}

pub struct BackendRow {
pub:
	key         []u8
	values      map[string]Value
	system_xmax i64
}

pub enum RowChangeKind {
	insert
	update
	delete
	keep
}

pub struct RowChange {
pub:
	kind RowChangeKind
	row  BackendRow
}

// open_backend opens SQL over a single external catalog.
pub fn open_backend(name string, backend Backend) !&Connection {
	if name == '' {
		return error('SQL catalog name cannot be empty')
	}
	mut conn := new_sql_connection(name)!
	conn.catalogs[name] = &CatalogConnection{
		catalog_name: name
		backend:      backend
	}
	return conn
}

fn (catalog CatalogConnection) lookup_table(name Identifier) !Table {
	if backend := catalog.backend {
		for table in backend.tables()! {
			if table.name.id() == name.id() {
				return table
			}
		}
	} else {
		if table := catalog.storage.tables[name.storage_id()] {
			return table
		}
	}
	return sqlstate_42p01('table', name.str())
}

fn (catalog CatalogConnection) has_schema(name string) !bool {
	if name in catalog.virtual_schemas {
		return true
	}
	if backend := catalog.backend {
		return name in backend.schema_names()!
	}
	return name in catalog.storage.schemas
}

// catalog_tables returns the physical tables in the current storage snapshot.
pub fn (catalog CatalogConnection) catalog_tables() ![]Table {
	if backend := catalog.backend {
		return backend.tables()
	}
	return catalog.storage.tables.values()
}

fn (row Row) backend_row(table Table, qualified bool) BackendRow {
	mut values := map[string]Value{}
	for col in table.columns {
		name := col.name.sub_entity_name
		values[name] = row.data[if qualified { col.name.id() } else { name }]
	}
	return BackendRow{ key: row.id, values: values }
}

fn (mut p PreparedStmt) query_backend(params map[string]Value) !Result {
	stmt := p.stmt
	requirement := access_for_statement(stmt)
	if stmt !is RollbackStatement && stmt !is CommitStatement
		&& !(stmt is SavepointStatement && stmt.action == .rollback_to) {
		p.c.authorize_access(requirement)!
	}
	result := p.execute_backend(params) or {
		p.c.report_access_result(requirement, false)!
		return err
	}
	if !p.explain {
		if result.command_tag !in ['CREATE SCHEMA 0', 'DROP SCHEMA 0', 'CREATE TABLE 0',
			'DROP TABLE 0', 'CREATE INDEX 0', 'DROP INDEX 0'] {
			p.c.track_committed_writes(stmt)
		}
		if stmt is CommitStatement || stmt is RollbackStatement {
			p.c.reset_transaction_state()
			p.c.pending_access.clear()
		} else if requirement.level in [.writer, .admin] && p.c.pg_transaction_status() == `T`
			&& requirement !in p.c.pending_access {
			p.c.pending_access << requirement
		}
	}
	p.c.report_access_result(requirement, true)!
	return result
}

// committed_write_count counts writable autocommit statements and committed
// explicit transactions with writes on this connection.
pub fn (conn Connection) committed_write_count() i64 {
	return conn.committed_writes
}

fn (mut conn Connection) track_committed_writes(stmt Stmt) {
	mut catalog := conn.catalog()
	if stmt is BranchStatement && stmt.change.action == .switch_branch {
		return
	}
	match stmt {
		CommitStatement {
			if catalog.transaction_writes {
				conn.committed_writes++
			}
			catalog.transaction_writes = false
			catalog.transaction_branch_write = false
		}
		RollbackStatement, StartTransactionStatement {
			catalog.transaction_writes = false
			catalog.transaction_branch_write = false
		}
		SchemaDefinition, DropSchemaStatement, TableDefinition, DropTableStatement, CreateIndexStatement,
		DropIndexStatement, CreateViewStatement, DropViewStatement, AlterTableConstraintStatement,
		AlterTableShapeStatement, InsertStatement, UpdateStatementSearched, DeleteStatementSearched,
		MergeStatement, SequenceGeneratorDefinition, AlterSequenceGeneratorStatement, DropSequenceGeneratorStatement,
		BranchStatement {
			state := if catalog.backend == none {
				catalog.storage.transaction_state
			} else {
				catalog.backend_state
			}
			if state == .active {
				catalog.transaction_writes = true
				catalog.transaction_branch_write = stmt is BranchStatement
			} else {
				conn.committed_writes++
			}
		}
		QueryExpression {
			if stmt.has_modifying_cte() {
				state := if catalog.backend == none {
					catalog.storage.transaction_state
				} else {
					catalog.backend_state
				}
				if state == .active {
					catalog.transaction_writes = true
				} else {
					conn.committed_writes++
				}
			}
		}
		else {}
	}
}

interface ReadOnlyTransactionBackend {
mut:
	begin_read_only_transaction() !
}

fn is_read_only_query(stmt Stmt) bool {
	return stmt is QueryExpression && !stmt.has_modifying_cte()
}

fn (mut p PreparedStmt) execute_backend(params map[string]Value) !Result {
	mut catalog := p.c.catalog()
	if mut backend := catalog.backend {
		stmt := p.stmt
		if catalog.backend_state == .aborted && (p.explain || (stmt !is RollbackStatement
			&& !(stmt is SavepointStatement && stmt.action == .rollback_to))) {
			return sqlstate_25p02()
		}
		if stmt is BranchStatement && stmt.change.action == .switch_branch {
			if catalog.backend_state == .active {
				return sqlstate_25001()
			}
			return p.query_internal(params)
		}
		match stmt {
			StartTransactionStatement {
				if p.explain {
					return stmt.explain(mut p.c, params, p.elapsed_parse)
				}
				if catalog.backend_state == .active {
					return sqlstate_25001()
				}
				if stmt.read_only && mut backend is ReadOnlyTransactionBackend {
					backend.begin_read_only_transaction()!
				} else {
					backend.begin()!
				}
				level := stmt.isolation or { TransactionIsolationLevel.read_committed }
				p.c.pg_set_read_only(stmt.read_only)
				p.c.tx_isolation = level
				p.c.tx_has_executed = false
				if mut backend is IsolationAwareBackend {
					backend.set_isolation_level(level)
				}
				catalog.savepoints.clear()
				catalog.backend_state = .active
				return new_result_msg('START TRANSACTION', p.elapsed_parse, 0)
			}
			CommitStatement {
				if p.explain {
					return stmt.explain(mut p.c, params, p.elapsed_parse)
				}
				if catalog.backend_state != .active {
					return sqlstate_2d000()
				}
				p.c.reauthorize_writes()!
				stmt.apply_commit_message(p.c, p.combined_params(params))!
				backend.commit()!
				catalog.savepoints.clear()
				catalog.backend_state = .not_active
				return new_result_msg('COMMIT', p.elapsed_parse, 0)
			}
			RollbackStatement {
				if p.explain {
					return stmt.explain(mut p.c, params, p.elapsed_parse)
				}
				if catalog.backend_state == .not_active {
					return sqlstate_2d000()
				}
				backend.rollback()
				catalog.savepoints.clear()
				catalog.backend_state = .not_active
				return new_result_msg('ROLLBACK', p.elapsed_parse, 0)
			}
			SavepointStatement {
				if p.explain {
					return sqlstate_42601('cannot EXPLAIN a savepoint statement')
				}
				return stmt.execute(mut p.c, mut catalog, mut backend, p.elapsed_parse)
			}
			SetCatalogStatement, SetSchemaStatement, SetTransactionStatement, ShowVariableStatement,
			CreateDatabaseStatement, SecurityStatement {
				return p.query_internal(params)
			}
			SchemaDefinition, DropSchemaStatement, TableDefinition, DropTableStatement, CreateIndexStatement,
			DropIndexStatement, CreateViewStatement, DropViewStatement, AlterTableConstraintStatement,
			AlterTableShapeStatement,
			QueryExpression,
			InsertStatement, UpdateStatementSearched, DeleteStatementSearched, MergeStatement, SequenceGeneratorDefinition,
			AlterSequenceGeneratorStatement, DropSequenceGeneratorStatement, BranchStatement {
				owns_projection := stmt is QueryExpression && !catalog.projecting_relations
				if owns_projection {
					catalog.projecting_relations = true
				}
				defer {
					if owns_projection {
						catalog.statement_relations = none
						catalog.projecting_relations = false
					}
				}
				is_read_query := is_read_only_query(p.stmt)
				if catalog.backend_state == .active {
					if !p.explain && !is_read_query
						&& (catalog.transaction_branch_write || (stmt is BranchStatement && catalog.transaction_writes)) {
						return error_with_code('a branch statement requires its own write transaction',
							sqlstate_to_int('25001'))
					}
					p.c.tx_has_executed = true
					return p.query_internal(params)
				}
				if is_read_query {
					backend.begin_read()!
				} else {
					backend.begin()!
				}
				defer {
					backend.rollback()
				}
				result := p.query_internal(params)!
				if !p.explain && !is_read_query {
					p.c.authorize_access(access_for_statement(stmt))!
					backend.commit()!
				}
				return result
			}
		}
	}
	return p.query_internal(params)
}
