module vsql

pub struct PgCopyTable {
pub:
	from_stdin bool
mut:
	table   Identifier
	columns []Identifier
}

// parse_pg_copy_table recognizes table COPY on the PostgreSQL wire endpoint.
pub fn parse_pg_copy_table(statement string) !(PgCopyTable, bool) {
	if !statement.to_lower().contains('copy') {
		return PgCopyTable{}, false
	}
	raw_tokens, _ := tokenize_sql(statement.trim_space(), false, true)!
	mut tokens := pg_identifier_tokens(raw_tokens)!
	if tokens.len == 0 || tokens[0].token != token_copy {
		return PgCopyTable{}, false
	}
	if tokens.last().token == token_operator_semicolon {
		tokens.delete_last()
	}
	unsupported := error_with_code('COPY supports a table and STDIN or STDOUT in text format',
		sqlstate_to_int('0A000'))
	if tokens.len < 4 {
		return unsupported
	}
	mut name := pg_copy_identifier(tokens[1]) or { return unsupported }
	mut i := 2
	if tokens[i].token == token_operator_period {
		part := pg_copy_identifier(tokens[i + 1])!
		name += '.${part}'
		i += 2
	}
	table := new_table_identifier(name)!
	mut columns := []Identifier{}
	if i < tokens.len && tokens[i].token == token_operator_left_paren {
		i++
		for {
			if i >= tokens.len {
				return sqlstate_42601('expected COPY column name')
			}
			raw := pg_copy_identifier(tokens[i])!
			column := new_column_identifier(raw)!
			if column in columns {
				return error_with_code('COPY column ${column} specified more than once',
					sqlstate_to_int('42701'))
			}
			columns << column
			i++
			if i < tokens.len && tokens[i].token == token_operator_right_paren {
				i++
				break
			}
			if i >= tokens.len || tokens[i].token != token_operator_comma {
				return sqlstate_42601('expected comma or closing parenthesis in COPY column list')
			}
			i++
		}
	}
	if i + 1 >= tokens.len {
		return sqlstate_42601('expected COPY direction and stream')
	}
	from_stdin := tokens[i].token == token_from
	if !(from_stdin && database_keyword(tokens[i + 1], 'STDIN'))
		&& !(tokens[i].token == token_to && database_keyword(tokens[i + 1], 'STDOUT')) {
		return unsupported
	}
	i += 2
	if i < tokens.len && tokens[i].token == token_with {
		i++
		if i == tokens.len {
			return sqlstate_42601('expected COPY options after WITH')
		}
	}
	if i < tokens.len {
		if i + 4 != tokens.len || tokens[i].token != token_operator_left_paren
			|| tokens[i + 1].token != token_format || !database_keyword(tokens[i + 2], 'TEXT')
			|| tokens[i + 3].token != token_operator_right_paren {
			return unsupported
		}
	}
	return PgCopyTable{ from_stdin: from_stdin, table: table, columns: columns }, true
}

pub fn (spec PgCopyTable) select_sql() string {
	names := if spec.columns.len == 0 {
		'*'
	} else {
		spec.columns.map(pg_copy_quote(it.sub_entity_name)).join(', ')
	}
	return 'SELECT ${names} FROM ${spec.table_sql()}'
}

pub fn (mut conn Connection) prepare_pg_copy_insert(spec PgCopyTable) !(PreparedStmt, []Column) {
	conn.authorize_access(access_for_statement(InsertStatement{}))!
	name := conn.resolve_table_identifier(spec.table, false)!
	catalog := conn.catalogs[name.catalog_name] or { return sqlstate_3d000(name.catalog_name) }
	table := catalog.lookup_table(name)!
	mut columns := []Column{}
	if spec.columns.len == 0 {
		columns = table.columns.clone()
	} else {
		for column in spec.columns {
			columns << conn.pg_resolve_column(table, column.sub_entity_name)!
		}
	}
	mut placeholders := []string{cap: columns.len}
	for i in 1 .. columns.len + 1 {
		placeholders << '$${i}'
	}
	names := columns.map(pg_copy_quote(it.name.sub_entity_name)).join(', ')
	stmt, _ := conn.prepare_pg('INSERT INTO ${spec.table_sql()} (${names}) VALUES (${placeholders.join(', ')})')!
	return stmt, columns
}

fn pg_copy_identifier(token Token) !string {
	if token.sym.v is IdentifierChain {
		return token.sym.v.identifier
	}
	// The lexer also classifies SQL keywords that can be used as identifiers,
	// such as PUBLIC. Only the identifier spelling is used to build the query.
	if token.sym.v is string {
		word := token.sym.v
		if word.len > 0 && is_identifier_char(word.runes()[0], false)
			&& word.runes().all(is_identifier_char(it, true)) {
			return word
		}
	}
	return sqlstate_42601('expected COPY table or column name')
}

fn pg_copy_quote(name string) string {
	return '"${pg_identifier_label(name).replace('"', '""')}"'
}

fn (spec PgCopyTable) table_sql() string {
	table := pg_copy_quote(spec.table.entity_name)
	if spec.table.schema_name == '' {
		return table
	}
	return pg_copy_quote(spec.table.schema_name) + '.' + table
}

pub fn (spec PgCopyTable) matches_load_target(name Identifier) bool {
	return spec.from_stdin && spec.table == name
}

pub fn (p PreparedStmt) pg_truncate_table() ?Identifier {
	stmt := p.stmt
	if !p.explain && stmt is DeleteStatementSearched && stmt.truncate {
		return stmt.table_name
	}
	return none
}

interface PgTableLoadBackend {
mut:
	mark_pg_table_load(Table) !
}

pub fn (mut conn Connection) pg_mark_table_load(identifier Identifier) ! {
	name := conn.resolve_table_identifier(identifier, false)!
	mut catalog := conn.catalog()
	table := catalog.lookup_table(name)!
	if mut backend := catalog.backend {
		if mut backend is PgTableLoadBackend {
			backend.mark_pg_table_load(table)!
		}
	}
}
