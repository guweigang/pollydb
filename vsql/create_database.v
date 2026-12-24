module vsql

import time

pub type CreateDatabaseHandler = fn (string, string) !

pub type MountDatabaseHandler = fn (string, string) !

pub fn (mut conn Connection) set_mount_database_handler(handler MountDatabaseHandler) {
	conn.mount_database_handler = handler
}

struct CreateDatabaseStatement {
	action string
	name   string
	engine string
}

// set_create_database_handler enables database creation for a hosted connection.
pub fn (mut conn Connection) set_create_database_handler(handler CreateDatabaseHandler) {
	conn.create_database_handler = handler
}

fn database_keyword(token Token, word string) bool {
	if token.sym.v is IdentifierChain {
		return token.sym.v.identifier.to_upper() == word
	}
	return false
}

fn parse_create_database(tokens []Token) !CreateDatabaseStatement {
	if tokens.len == 0 || tokens[0].token != token_literal_identifier {
		return sqlstate_42601('expected a database name')
	}
	raw := (tokens[0].sym.v as IdentifierChain).identifier
	name := if raw.starts_with('"') {
		raw[1..raw.len - 1].replace('""', '"')
	} else {
		raw.to_lower()
	}
	if tokens.len == 1 {
		return CreateDatabaseStatement{ name: name, engine: 'pollytree' }
	}
	mut i := 1
	if tokens[i].token == token_with {
		i++
	}
	if i < tokens.len && security_keyword(tokens[i], 'TEMPLATE') {
		return parse_pg_database_options(CreateDatabaseStatement{ name: name, engine: 'pollytree' }, tokens[i..])
	}
	if i >= tokens.len || !database_keyword(tokens[i], 'ENGINE') {
		return sqlstate_42601('expected ENGINE in CREATE DATABASE')
	}
	i++
	if i < tokens.len && tokens[i].token == token_operator_equals {
		i++
	}
	if i + 1 != tokens.len {
		return sqlstate_42601('expected one engine name in CREATE DATABASE')
	}
	engine := match tokens[i].token {
		token_literal_identifier { (tokens[i].sym.v as IdentifierChain).identifier }
		token_literal_string { (tokens[i].sym.v as &Value).string_value() }
		else { return sqlstate_42601('expected an engine name') }
	}
	return CreateDatabaseStatement{ name: name, engine: engine.to_lower() }
}

fn (stmt CreateDatabaseStatement) execute(mut conn Connection, elapsed_parse time.Duration) !Result {
	if conn.pg_transaction_status() != `I` {
		return error_with_code('CREATE DATABASE cannot run inside a transaction', sqlstate_to_int('25001'))
	}
	if stmt.action != '' {
		mount := conn.mount_database_handler or { return error_with_code('requires a management connection', sqlstate_to_int('0A000')) }
		timer := start_timer()
		mount(stmt.action, stmt.name)!
		return new_result_msg(stmt.action.to_upper() + ' DATABASE', elapsed_parse, timer.elapsed())
	}
	handler := conn.create_database_handler or {
		return error_with_code('CREATE DATABASE is unavailable on this connection', sqlstate_to_int('0A000'))
	}
	t := start_timer()
	handler(stmt.name, stmt.engine)!
	return new_result_msg('CREATE DATABASE', elapsed_parse, t.elapsed())
}
