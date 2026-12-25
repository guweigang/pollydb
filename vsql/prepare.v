// prepare.v is for prepared statements.

module vsql

import core
import time

// All possible root statments.
type Stmt = AlterSequenceGeneratorStatement
	| AlterTableConstraintStatement
	| AlterTableShapeStatement
	| BranchStatement
	| CommitStatement
	| CreateDatabaseStatement
	| CreateIndexStatement
	| CreateViewStatement
	| DeleteStatementSearched
	| DropIndexStatement
	| DropSchemaStatement
	| DropSequenceGeneratorStatement
	| DropTableStatement
	| DropViewStatement
	| InsertStatement
	| MergeStatement
	| QueryExpression
	| RollbackStatement
	| SavepointStatement
	| SecurityStatement
	| SchemaDefinition
	| SequenceGeneratorDefinition
	| SetCatalogStatement
	| SetSchemaStatement
	| SetTransactionStatement
	| ShowVariableStatement
	| StartTransactionStatement
	| TableDefinition
	| UpdateStatementSearched

// A prepared statement is compiled and validated, but not executed. It can then
// be executed with a set of host parameters to be substituted into the
// statement. Each invocation requires all host parameters to be passed in.
pub struct PreparedStmt {
	stmt Stmt
	// params can be set on the statement and will be merged with the extra
	// params at execution time. If name collisions occur, the params provided
	// at execution time will take precedence.
	params map[string]Value
	// explain is true if the query was prefixed with EXPLAIN. The EXPLAIN is
	// removed from the query before parsing since this keyword is not part of
	// the SQL standard.
	explain bool
mut:
	c             &Connection
	elapsed_parse time.Duration
}

@[heap]
struct PreparedQueryExecBox {
mut:
	result Result
	err    ?IError
}

// Execute the prepared statement.
pub fn (mut p PreparedStmt) query(params map[string]Value) !Result {
	p.c.require_idle_cursor()!
	mut box := &PreparedQueryExecBox{}
	stmt_ptr := &p
	core.run_in_closure_scope(fn [stmt_ptr, params, mut box] () {
		mut ps := unsafe { stmt_ptr }
		box.result = ps.query_backend(params) or {
			if err.code() != row_lock_yield_code {
				ps.c.transaction_aborted()
			}
			box.err = err
			return
		}
	})
	if err := box.err {
		return err
	}
	return box.result
}

fn (p PreparedStmt) combined_params(params map[string]Value) map[string]Value {
	mut all_params := params.clone()
	for k, v in p.params {
		if k !in all_params {
			all_params[k] = v
		}
	}

	return all_params
}

fn (mut p PreparedStmt) query_internal(params map[string]Value) !Result {
	previous := p.c.explaining
	p.c.explaining = p.explain
	defer { p.c.explaining = previous }
	all_params := p.combined_params(params)
	stmt := p.stmt
	match stmt {
		SecurityStatement {
			if p.explain || p.c.pg_transaction_status() != `I` {
				return error_with_code('authorization commands run as standalone SQL statements', sqlstate_to_int('25001'))
			}
			return stmt.execute(p.c, all_params, p.elapsed_parse)
		}
		BranchStatement {
			if p.explain {
				return sqlstate_42601('cannot EXPLAIN branch statements')
			}
			return stmt.execute(p.c, all_params, p.elapsed_parse)
		}
		CreateDatabaseStatement {
			if p.explain {
				return sqlstate_42601('cannot EXPLAIN CREATE DATABASE')
			}
			return stmt.execute(mut p.c, p.elapsed_parse)
		}
		CreateIndexStatement, DropIndexStatement, CreateViewStatement, DropViewStatement, AlterTableConstraintStatement,
		AlterTableShapeStatement {
			if p.explain {
				return sqlstate_42601('cannot EXPLAIN this DDL statement')
			}
			return stmt.execute(mut p.c, p.elapsed_parse)
		}
		AlterSequenceGeneratorStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		CommitStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		SchemaDefinition {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		SequenceGeneratorDefinition {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		TableDefinition {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		DeleteStatementSearched {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		DropSchemaStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		DropSequenceGeneratorStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		DropTableStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		InsertStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		MergeStatement {
			if p.explain {
				return sqlstate_42601('cannot EXPLAIN MERGE')
			}
			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		RollbackStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		SavepointStatement {
			return error_with_code('savepoints require a PollyDB storage backend', sqlstate_to_int('0A000'))
		}
		SetCatalogStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		SetSchemaStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		SetTransactionStatement {
			if p.explain {
				return sqlstate_42601('Cannot EXPLAIN SET TRANSACTION')
			}
			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		ShowVariableStatement {
			if p.explain {
				return sqlstate_42601('Cannot EXPLAIN SHOW')
			}
			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		QueryExpression {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		StartTransactionStatement {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
		UpdateStatementSearched {
			if p.explain {
				return stmt.explain(mut p.c, all_params, p.elapsed_parse)
			}

			return stmt.execute(mut p.c, all_params, p.elapsed_parse)
		}
	}
}
