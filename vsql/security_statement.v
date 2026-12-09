module vsql

import time

pub enum SecurityAction {
	create_role
	restore_role
	restore_owner
	restore_grant
	create_user
	password
	enable_user
	disable_user
	grant
	revoke
	grant_sysadmin
	revoke_sysadmin
	create_token
	revoke_token
	branch_mode
	grants
	tokens
	audit
}

pub struct SecurityCommand {
pub:
	action   SecurityAction
	name     string
	database string
	role     string
	value    string
	limit    int
	login bool
	sysadmin bool
}

pub type SecurityHandler = fn (SecurityCommand) ![]BackendRow

struct SecurityStatement {
	command SecurityCommand
	value   BranchCommit
}

fn security_keyword(token Token, word string) bool {
	return database_keyword(token, word) || (token.sym.v is string && token.sym.v == word)
}

fn is_security_statement(tokens []Token) bool {
	if tokens.len < 2 {
		return false
	}
	return tokens[0].token in [token_grant, token_revoke]
		|| (tokens[0].token in [token_create, token_alter] && tokens[1].token == token_user)
		|| (tokens[0].token == token_create && security_keyword(tokens[1], 'TOKEN'))
		|| (tokens.len >= 5 && tokens[0].token == token_alter && security_keyword(tokens[1], 'BRANCH')
			&& tokens[3].token == token_set && security_keyword(tokens[4], 'WRITE_MODE'))
}

fn security_identifier(token Token) !string {
	return branch_name(token) or {
		return sqlstate_42601('expected an identifier; SQL keywords require double quotes')
	}
}

fn parse_security_statement(tokens []Token) !SecurityStatement {
	first := tokens[0].token
	if first in [token_grant, token_revoke] && !security_keyword(tokens[1], 'TOKEN') {
		return parse_membership_statement(tokens)!
	}
	if tokens.len < 3 {
		return sqlstate_42601('expected an account, branch, or token name')
	}
	name := security_identifier(tokens[2])!
	if tokens[1].token == token_user {
		if first == token_alter && tokens.len == 4 {
			if security_keyword(tokens[3], 'LOGIN') || security_keyword(tokens[3], 'NOLOGIN') {
				return SecurityStatement{
					command: SecurityCommand{
						name:   name
						action: if security_keyword(tokens[3], 'LOGIN') {
							.enable_user
						} else {
							.disable_user
						}
					}
				}
			}
		}
		if tokens.len < 6 || tokens[3].token != token_with || !security_keyword(tokens[4], 'PASSWORD') {
			return sqlstate_42601('expected WITH PASSWORD followed by a bound password')
		}
		value, end := parse_branch_commit(tokens, 5)!
		if end != tokens.len || value.parameter == '' {
			return sqlstate_42601('bind the password as a parameter')
		}
		return SecurityStatement{
			command: SecurityCommand{
				name:   name
				action: if first == token_create {
					.create_user
				} else {
					.password
				}
			}
			value:   value
		}
	}
	if security_keyword(tokens[1], 'TOKEN') {
		if first == token_revoke && tokens.len == 3 {
			return SecurityStatement{ command: SecurityCommand{ name: name, action: .revoke_token } }
		}
		if first == token_create && tokens.len >= 5 && security_keyword(tokens[3], 'UNTIL') {
			value, end := parse_branch_commit(tokens, 4)!
			if end == tokens.len {
				return SecurityStatement{
					command: SecurityCommand{ name: name, action: .create_token }
					value:   value
				}
			}
		}
		return sqlstate_42601('expected CREATE TOKEN name UNTIL timestamp or REVOKE TOKEN name')
	}
	if tokens.len >= 7 && tokens[5].token == token_operator_equals {
		value, end := parse_branch_commit(tokens, 6)!
		if end == tokens.len {
			return SecurityStatement{
				command: SecurityCommand{ name: name, action: .branch_mode }
				value:   value
			}
		}
	}
	return sqlstate_42601('expected ALTER BRANCH name SET WRITE_MODE = mode')
}

fn parse_membership_statement(tokens []Token) !SecurityStatement {
	grant := tokens[0].token == token_grant
	direction := if grant { token_to } else { token_from }
	if security_keyword(tokens[1], 'SYSADMIN') && tokens.len == 4 && tokens[2].token == direction {
		return SecurityStatement{
			command: SecurityCommand{
				name:   security_identifier(tokens[3])!
				action: if grant {
					.grant_sysadmin
				} else {
					.revoke_sysadmin
				}
			}
		}
	}
	if tokens.len == 7 && tokens[2].token == token_on && security_keyword(tokens[3], 'DATABASE')
		&& tokens[5].token == direction {
		for role in ['READER', 'WRITER', 'ADMIN'] {
			if security_keyword(tokens[1], role) {
				return SecurityStatement{
					command: SecurityCommand{
						name:     security_identifier(tokens[6])!
						database: security_identifier(tokens[4])!
						role:     role.to_lower()
						action:   if grant { .grant } else { .revoke }
					}
				}
			}
		}
	}
	return sqlstate_42601('expected GRANT role ON DATABASE name TO user or REVOKE role ON DATABASE name FROM user')
}

pub fn (mut conn Connection) set_security_handler(handler SecurityHandler) {
	conn.security_handler = handler
}

fn token_result_column() Column {
	return Column{ name: Identifier{ sub_entity_name: 'TOKEN' }, typ: Type{ typ: .is_varchar }, not_null: true }
}

fn (stmt SecurityStatement) execute(conn &Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	handler := conn.security_handler or { return error_with_code('PollyHub is unavailable on this connection', sqlstate_to_int('0A000')) }
	t := start_timer()
	data := handler(SecurityCommand{ ...stmt.command, value: stmt.value.text(params)! })!
	if stmt.command.action == .create_token {
		return new_result([token_result_column()], data.map(Row{ data: it.values }), elapsed_parse, t.elapsed())
	}
	tag := match stmt.command.action {
		.create_role { 'CREATE ROLE' }
		.restore_role, .restore_grant { 'ALTER ROLE' }
		.restore_owner { 'ALTER DATABASE' }
		.create_user { 'CREATE USER' }
		.grant, .grant_sysadmin { 'GRANT' }
		.revoke, .revoke_sysadmin { 'REVOKE' }
		.revoke_token { 'REVOKE TOKEN' }
		.branch_mode { 'ALTER BRANCH' }
		else { 'ALTER USER' }
	}
	return new_result_msg(tag, elapsed_parse, t.elapsed())
}

fn security_query_plan(name string) ?TableFunctionPlan {
	labels := match name {
		'POLLY_GRANTS' { ['USER_NAME', 'DATABASE_NAME', 'ROLE'] }
		'POLLY_TOKENS' { ['TOKEN_NAME', 'EXPIRES_AT', 'REVOKED'] }
		'POLLY_AUDIT_LOG' {
			['USER_NAME', 'DATABASE_ID', 'BRANCH_NAME', 'OPERATION', 'PROTOCOL', 'ALLOWED',
				'OCCURRED_AT']
		}
		else { return none }
	}
	return TableFunctionPlan{
		columns: labels.map(Column{
			name:     Identifier{ sub_entity_name: it }
			typ:      Type{
				typ: if it in ['REVOKED', 'ALLOWED'] {
					.is_boolean
				} else if it in ['EXPIRES_AT', 'OCCURRED_AT'] {
					.is_bigint
				} else {
					.is_varchar
				}
			}
			not_null: true
		})
		detail:  name
	}
}

fn security_query(request TableFunctionRequest, handler SecurityHandler) ![]BackendRow {
	mut command := SecurityCommand{ action: .tokens }
	if request.name != 'POLLY_TOKENS' {
		if request.args.len == 0 || request.args[0].is_null || !request.args[0].typ.uses_string() {
			return error_with_code('expected a database name', sqlstate_to_int('22023'))
		}
		if request.name == 'POLLY_GRANTS' {
			command = SecurityCommand{ action: .grants, database: request.args[0].string_value() }
		} else {
			if request.args.len != 2 || request.args[1].is_null || !request.args[1].typ.uses_int()
				|| request.args[1].int_value() < 1 || request.args[1].int_value() > 1000 {
				return error_with_code('audit row limit must be between 1 and 1000', sqlstate_to_int('22023'))
			}
			command = SecurityCommand{ action: .audit, database: request.args[0].string_value(), limit: int(request.args[1].int_value()) }
		}
	}
	return handler(command)
}
