module vsql

import time

pub enum SqlAccessLevel {
	reader
	writer
	admin
	sysadmin
}

pub enum SqlHeadAccess {
	observe
	direct
	merge
}

pub struct SqlAccess {
pub:
	level     SqlAccessLevel
	head      SqlHeadAccess
	branch    string
	operation string
}

pub type SqlAccessHandler = fn (SqlAccess) !
pub type SqlAccessResultHandler = fn (SqlAccess, bool) !
pub type SqlAccessBatchResultHandler = fn ([]SqlAccessOutcome) !
pub type SqlPeerAccessHandler = fn (string, SqlAccess) !
pub type SqlCurrentBranch = fn () string

pub fn (mut conn Connection) set_access_handler(handler SqlAccessHandler) {
	conn.access_handler = handler
}

pub fn (mut conn Connection) set_access_result_handler(handler SqlAccessResultHandler) {
	conn.access_result_handler = handler
}

pub struct SqlAccessOutcome {
pub:
	access    SqlAccess
	allowed   bool
	timestamp i64
}

@[heap]
struct SqlAccessAuditBatch {
mut:
	outcomes []SqlAccessOutcome
}

pub fn (mut conn Connection) set_access_batch_result_handler(handler SqlAccessBatchResultHandler) {
	conn.access_batch_result_handler = handler
}

// A catalog batch buffers audit outcomes. Authorization itself still runs for
// each statement using the active branch and the latest permission snapshot.
pub fn (mut conn Connection) pg_begin_catalog_audit() {
	if conn.access_batch_result_handler != none {
		conn.access_audit_batch = &SqlAccessAuditBatch{}
	}
}

// Complete persistence before any part of the reply can be returned.
pub fn (mut conn Connection) pg_finish_catalog_audit() ! {
	if batch := conn.access_audit_batch {
		conn.access_audit_batch = none
		if handler := conn.access_batch_result_handler {
			if batch.outcomes.len > 0 {
				handler(batch.outcomes) or {
					conn.abort_pg_transaction()
					return err
				}
			}
		}
	}
}

fn (conn &Connection) report_access_result(requirement SqlAccess, allowed bool) ! {
	if handler := conn.access_batch_result_handler {
		branch := if requirement.branch == '' { conn.active_branch() } else { requirement.branch }
		outcome := SqlAccessOutcome{SqlAccess{ ...requirement, branch: branch }, allowed, time.utc().unix_nano()}
		if group := conn.access_audit_batch {
			mut batch := group
			batch.outcomes << outcome
		} else {
			handler([outcome])!
		}
		return
	}
	if handler := conn.access_result_handler {
		branch := if requirement.branch == '' { conn.active_branch() } else { requirement.branch }
		handler(SqlAccess{ ...requirement, branch: branch }, allowed)!
	}
}

pub fn (mut conn Connection) set_peer_access_handler(handler SqlPeerAccessHandler) {
	conn.peer_access_handler = handler
}

pub fn (conn &Connection) authorize_peer_access(name string, requirement SqlAccess) ! {
	handler := conn.peer_access_handler or {
		return error_with_code('peer authorization is unavailable', sqlstate_to_int('42501'))
	}
	handler(name, requirement)!
}

pub fn (mut conn Connection) set_current_branch_provider(provider SqlCurrentBranch) {
	conn.current_branch_provider = provider
}

pub fn (conn &Connection) active_branch() string {
	if provider := conn.current_branch_provider {
		return provider()
	}
	return 'main'
}

pub fn (conn &Connection) authorize_access(requirement SqlAccess) ! {
	if conn.pg_read_only && requirement.head != .observe {
		return error_with_code('cannot write in a read-only transaction', sqlstate_to_int('25006'))
	}
	if handler := conn.access_handler {
		branch := if requirement.branch == '' { conn.active_branch() } else { requirement.branch }
		access := SqlAccess{ ...requirement, branch: branch }
		handler(access) or {
			if conn.access_batch_result_handler != none {
				conn.report_access_result(access, false)!
			}
			return err
		}
	}
}

fn access_for_statement(stmt Stmt) SqlAccess {
	return match stmt {
		CommitStatement { SqlAccess{ operation: 'commit' } }
		RollbackStatement { SqlAccess{ operation: 'rollback' } }
		CreateDatabaseStatement { SqlAccess{ level: .sysadmin, operation: 'create_database' } }
		DeleteStatementSearched {
			if stmt.truncate {
				SqlAccess{ level: .admin, head: .direct, operation: 'schema_write' }
			} else {
				SqlAccess{ level: .writer, head: .direct, operation: 'data_write' }
			}
		}
		InsertStatement, UpdateStatementSearched, MergeStatement {
			SqlAccess{ level: .writer, head: .direct, operation: 'data_write' }
		}
		SchemaDefinition, DropSchemaStatement, TableDefinition, DropTableStatement, CreateIndexStatement,
		DropIndexStatement, CreateViewStatement, DropViewStatement, AlterTableConstraintStatement,
		AlterTableShapeStatement, SequenceGeneratorDefinition, AlterSequenceGeneratorStatement,
		DropSequenceGeneratorStatement {
			SqlAccess{ level: .admin, head: .direct, operation: 'schema_write' }
		}
		BranchStatement { branch_access(stmt.change) }
		SecurityStatement { SqlAccess{ operation: 'authorization_statement' } }
		QueryExpression {
			if stmt.has_modifying_cte() {
				SqlAccess{ level: .writer, head: .direct, operation: 'data_write' }
			} else {
				SqlAccess{ operation: 'query' }
			}
		}
		else { SqlAccess{ operation: 'query' } }
	}
}

fn branch_access(change BranchChange) SqlAccess {
	return match change.action {
		.switch_branch { SqlAccess{ branch: change.target, operation: 'switch_branch' } }
		.create, .create_at_commit, .create_from_tag {
			SqlAccess{ level: .writer, head: .direct, branch: change.target, operation: 'create_branch' }
		}
		.merge {
			SqlAccess{ level: .writer, head: .merge, branch: change.target, operation: 'merge_branch' }
		}
		.create_tag { SqlAccess{ level: .writer, operation: 'create_tag' } }
		.revert_commit, .pick_commit {
			SqlAccess{ level: .writer, head: .direct, operation: change.action.str() }
		}
		.rename {
			SqlAccess{ level: .admin, head: .direct, branch: change.source, operation: 'rename_branch' }
		}
		.drop, .reset {
			SqlAccess{ level: .admin, head: .direct, branch: change.target, operation: change.action.str() }
		}
		.rebase_branch {
			SqlAccess{ level: .admin, head: .direct, branch: change.source, operation: 'rebase_branch' }
		}
		.pull_branch {
			SqlAccess{ level: .admin, head: .direct, branch: change.source, operation: 'pull_branch' }
		}
		.amend_commit, .rebuild_indexes {
			SqlAccess{ level: .admin, head: .direct, operation: change.action.str() }
		}
		else { SqlAccess{ level: .admin, operation: change.action.str() } }
	}
}

fn (mut conn Connection) reauthorize_writes() ! {
	conn.authorize_access(SqlAccess{ operation: 'commit' })!
	for request in conn.pending_access {
		conn.authorize_access(request)!
	}
}
