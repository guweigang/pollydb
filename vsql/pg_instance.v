module vsql

// pg_dump emits these options for a database with the portable UTF-8/C
// configuration. The reserved tablespace aliases preserve its storage engine.
fn parse_pg_database_options(statement CreateDatabaseStatement, tokens []Token) !CreateDatabaseStatement {
	mut engine := statement.engine
	mut i := 0
	mut seen := map[string]bool{}
	for i < tokens.len {
		option := pg_copy_identifier(tokens[i])!.to_upper()
		i++
		if i >= tokens.len || tokens[i].token != token_operator_equals {
			return sqlstate_42601('expected = in CREATE DATABASE options')
		}
		i++
		if i >= tokens.len || option in seen {
			return sqlstate_42601('missing or duplicate CREATE DATABASE option')
		}
		seen[option] = true
		raw := if tokens[i].token == token_literal_string {
			(tokens[i].sym.v as &Value).string_value()
		} else {
			pg_copy_identifier(tokens[i])!.trim('"')
		}
		value := raw.to_lower()
		i++
		if option == 'TABLESPACE' {
			engine = match value {
				'pg_default', 'pollydb_pollytree' { 'pollytree' }
				'pollydb_file' { 'file' }
				'pollydb_memory' { 'memory' }
				else {
					return error_with_code('unknown PollyDB engine tablespace: ${raw}',
						sqlstate_to_int('0A000'))
				}
			}
			continue
		}
		valid := match option {
			'TEMPLATE' { value == 'template0' }
			'ENCODING' { value == 'utf8' }
			'LOCALE_PROVIDER' { value == 'libc' }
			'LOCALE', 'LC_COLLATE', 'LC_CTYPE' { value == 'c' }
			else { false }
		}
		if !valid {
			return error_with_code('unsupported CREATE DATABASE option ${option} = ${raw}',
				sqlstate_to_int('0A000'))
		}
	}
	return CreateDatabaseStatement{ ...statement, engine: engine }
}

fn parse_pg_instance_security(tokens []Token) !SecurityStatement {
	first := tokens[0].token
	if security_keyword(tokens[1], 'ROLE') {
		name := security_identifier(tokens[2])!
		if first == token_create && tokens.len == 3 {
			return SecurityStatement{ command: SecurityCommand{ action: .create_role, name: name } }
		}
		if first == token_alter && tokens.len == 10 && security_keyword(tokens[3], 'IN')
			&& security_keyword(tokens[4], 'DATABASE') && tokens[6].token == token_set
			&& security_keyword(tokens[8], 'TO') && tokens[9].token == token_literal_string {
			if security_identifier(tokens[7])! == 'pollydb.access' {
				role := (tokens[9].sym.v as &Value).string_value()
				if role !in ['reader', 'writer', 'admin'] {
					return sqlstate_42601('unknown PollyHub database role')
				}
				return SecurityStatement{
					command: SecurityCommand{
						action:   .restore_grant
						name:     name
						database: security_identifier(tokens[5])!
						role:     role
					}
				}
			}
		}
		if first == token_alter && tokens.len >= 6 && tokens[3].token == token_with {
			return parse_pg_role_attributes(name, tokens[4..])
		}
		return sqlstate_42601('unsupported CREATE ROLE or ALTER ROLE options')
	}
	if first == token_alter && tokens.len == 7 && security_keyword(tokens[1], 'DATABASE')
		&& tokens[3].token == token_set && security_keyword(tokens[5], 'TO')
		&& tokens[6].token == token_literal_string
		&& security_identifier(tokens[4])! == 'pollydb.owner' {
		return SecurityStatement{
			command: SecurityCommand{
				action:   .restore_owner
				database: security_identifier(tokens[2])!
				name:     (tokens[6].sym.v as &Value).string_value()
			}
		}
	}
	return error_with_code('unsupported ALTER DATABASE option', sqlstate_to_int('0A000'))
}

fn parse_pg_role_attributes(name string, tokens []Token) !SecurityStatement {
	mut admin := false
	mut login := false
	mut admin_set := false
	mut login_set := false
	for token in tokens {
		option := pg_copy_identifier(token)!.to_upper()
		match option {
			'SUPERUSER', 'NOSUPERUSER' {
				if admin_set { return sqlstate_42601('duplicate role privilege') }
				admin = option == 'SUPERUSER'
				admin_set = true
			}
			'LOGIN', 'NOLOGIN' {
				if login_set { return sqlstate_42601('duplicate role login setting') }
				login = option == 'LOGIN'
				login_set = true
			}
			'NOINHERIT', 'INHERIT', 'NOCREATEROLE', 'NOCREATEDB', 'CREATEROLE', 'CREATEDB',
			'NOREPLICATION', 'NOBYPASSRLS' {
			}
			else {
				return error_with_code('unsupported PostgreSQL role option ${option}', sqlstate_to_int('0A000'))
			}
		}
	}
	if !admin_set || !login_set
		|| tokens.any(security_keyword(it, 'CREATEROLE') || security_keyword(it, 'CREATEDB')) != admin {
		return error_with_code('role attributes must match a PollyHub user or system administrator',
			sqlstate_to_int('0A000'))
	}
	return SecurityStatement{
		command: SecurityCommand{ action: .restore_role, name: name, login: login, sysadmin: admin }
	}
}
