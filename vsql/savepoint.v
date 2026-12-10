module vsql

import time

enum SavepointAction {
	create
	rollback_to
	release
}

struct SavepointStatement {
	action SavepointAction
	name   string
}

struct SqlSavepoint {
	name                     string
	current_schema           string
	transaction_writes       bool
	transaction_branch_write bool
	pending_access           []SqlAccess
}

fn parse_savepoint_statement(tokens []Token) !SavepointStatement {
	if tokens.len == 0 {
		return SavepointStatement{}
	}
	mut index := 1
	action := match tokens[0].token {
		token_savepoint { SavepointAction.create }
		token_release { SavepointAction.release }
		token_rollback {
			if index < tokens.len && tokens[index].token in [token_work, token_transaction] {
				index++
			}
			if index >= tokens.len || tokens[index].token != token_to {
				return SavepointStatement{}
			}
			index++
			SavepointAction.rollback_to
		}
		else { return SavepointStatement{} }
	}
	if action != .create && index < tokens.len && tokens[index].token == token_savepoint {
		index++
	}
	if index + 1 != tokens.len {
		return sqlstate_42601('expected a savepoint name')
	}
	token := tokens[index]
	if token.token != token_literal_identifier && (!(token.sym.v is string)
		|| is_reserved_word(token.sym.v as string)) {
		return sqlstate_42601('expected a savepoint name')
	}
	name := new_column_identifier(pg_copy_identifier(token)!)!
	return SavepointStatement{ action: action, name: name.sub_entity_name }
}

fn (stmt SavepointStatement) execute(mut conn Connection, mut catalog CatalogConnection, mut backend Backend, elapsed_parse time.Duration) !Result {
	if catalog.backend_state == .not_active {
		return error_with_code('savepoint statements require a transaction block', sqlstate_to_int('25P01'))
	}
	if stmt.action == .create {
		backend.create_savepoint()
		catalog.savepoints << SqlSavepoint{
			name:                     stmt.name
			current_schema:           conn.current_schema
			transaction_writes:       catalog.transaction_writes
			transaction_branch_write: catalog.transaction_branch_write
			pending_access:           conn.pending_access.clone()
		}
		return new_result_msg('SAVEPOINT', elapsed_parse, 0)
	}
	for index := catalog.savepoints.len - 1; index >= 0; index-- {
		point := catalog.savepoints[index]
		if point.name != stmt.name {
			continue
		}
		if stmt.action == .release {
			backend.discard_savepoints(index)
			catalog.savepoints = catalog.savepoints[..index].clone()
			return new_result_msg('RELEASE', elapsed_parse, 0)
		}
		backend.restore_savepoint(index)
		catalog.savepoints = catalog.savepoints[..index + 1].clone()
		catalog.backend_state = .active
		catalog.transaction_writes = point.transaction_writes
		catalog.transaction_branch_write = point.transaction_branch_write
		conn.current_schema = point.current_schema
		conn.pending_access = point.pending_access.clone()
		return new_result_msg('ROLLBACK TO', elapsed_parse, 0)
	}
	return error_with_code('savepoint does not exist: ${stmt.name}', sqlstate_to_int('3B001'))
}
