module vsql

import strconv

pub fn (mut conn Connection) pg_set_catalog_search_path() {
	conn.current_schema = 'PG_CATALOG'
}

pub fn (mut conn Connection) pg_set_read_only(enabled bool) {
	conn.pg_read_only = enabled
	conn.pg_shared_snapshot = false
}

pub fn (mut conn Connection) pg_set_shared_snapshot_mode() {
	conn.pg_read_only = true
	conn.pg_shared_snapshot = true
	conn.tx_isolation = .repeatable_read
}

pub fn (conn &Connection) transaction_isolation() TransactionIsolationLevel {
	return conn.tx_isolation
}

pub fn (mut conn Connection) set_transaction_isolation(level TransactionIsolationLevel) {
	conn.tx_isolation = level
}

pub fn (mut conn Connection) reset_transaction_state() {
	conn.pg_read_only = false
	conn.pg_shared_snapshot = false
	conn.tx_isolation = .read_committed
	conn.tx_has_executed = false
}

pub fn (mut conn Connection) pg_check_dump_lock(names string) ! {
	if conn.pg_transaction_status() != `T` {
		return error_with_code('LOCK TABLE requires a transaction', sqlstate_to_int('25P01'))
	}
	conn.authorize_access(SqlAccess{ operation: 'query' })!
	raw_tokens, _ := tokenize_sql(names, false, true)!
	tokens := pg_identifier_tokens(raw_tokens)!
	mut parts := []string{}
	for token in tokens {
		if token.token == token_operator_comma {
			conn.resolve_table_identifier(new_table_identifier(parts.join(''))!, false)!
			parts.clear()
		} else if token.token == token_operator_period {
			parts << '.'
		} else {
			parts << pg_copy_identifier(token)!
		}
	}
	conn.resolve_table_identifier(new_table_identifier(parts.join(''))!, false)!
}

pub fn (mut conn Connection) pg_sequence_state(raw_name string) !Sequence {
	name := conn.resolve_schema_identifier(new_pg_table_identifier(raw_name.trim_space())!)!
	mut catalog := conn.catalog()
	if backend := catalog.backend {
		for seq in backend.sequences(name.schema_name)! {
			if seq.name.entity_name == name.entity_name {
				return seq
			}
		}
		return sqlstate_42p01('sequence', name.str())
	}
	return catalog.storage.sequence(name)
}

// pg_prepare_restore_sequence_value parses the three-argument form emitted by pg_dump.
pub fn (mut conn Connection) pg_prepare_restore_sequence_value(statement string) !(PreparedStmt, i64) {
	tokens := tokenize(statement.trim_space())!
	mut i := 5
	if tokens.len < 10 || tokens[4].token != token_operator_left_paren
		|| tokens[i].token != token_literal_string || tokens[i + 1].token != token_operator_comma {
		return sqlstate_42601('expected setval(sequence, value, is_called)')
	}
	raw_name := (tokens[i].sym.v as &Value).str()
	i += 2
	mut raw := ''
	if i < tokens.len && tokens[i].token == token_operator_minus {
		raw = '-'
		i++
	}
	if i + 3 >= tokens.len || tokens[i].token != token_literal_number
		|| tokens[i + 1].token != token_operator_comma
		|| tokens[i + 2].token !in [token_true, token_false]
		|| tokens[i + 3].token != token_operator_right_paren || i + 4 != tokens.len {
		return sqlstate_42601('expected setval(sequence, value, is_called)')
	}
	value := strconv.parse_int(raw + (tokens[i].sym.v as string), 10, 64)!
	name := new_pg_table_identifier(raw_name)!
	stmt := PreparedStmt{
		stmt: AlterSequenceGeneratorStatement{
			name:          name
			pg_set_value:  value
			pg_set_called: tokens[i + 2].token == token_true
		}
		c:    &conn
	}
	return stmt, value
}

pub fn (mut conn Connection) pg_restore_sequence_value(statement string) !i64 {
	mut stmt, value := conn.pg_prepare_restore_sequence_value(statement)!
	stmt.query({})!
	return value
}

// pg_restore_ddl_sql accepts the PostgreSQL spellings that use PollyDB's
// ordinary tables, indexes and single-value sequence cache.
pub fn pg_restore_ddl_sql(statement string, dump_session bool) !string {
	lower := statement.to_lower()
	if !(lower.starts_with('alter table ') || lower.starts_with('create index ')
		|| lower.starts_with('create sequence ')) {
		return statement
	}
	text := statement.trim_space().trim_right(';')
	tokens := tokenize(text)!
	if tokens.len < 4 {
		return statement
	}
	if tokens[0].token == token_alter && tokens[1].token == token_table
		&& tokens[2].token == token_only {
		return pg_remove_tokens(text, tokens[1].end, tokens[2].end)
	}
	if lower.starts_with('create sequence ') {
		return pg_restore_sequence_ddl(text, tokens, dump_session)
	}
	for i in 2 .. tokens.len - 1 {
		if lower.starts_with('create index ') && tokens[i].token == token_using
			&& database_keyword(tokens[i + 1], 'BTREE') {
			return pg_remove_tokens(text, tokens[i - 1].end, tokens[i + 1].end)
		}
	}
	return statement
}

// These statements are emitted as independently committed parallel restore jobs.
pub fn (p PreparedStmt) is_pg_restore_post_data_ddl() bool {
	return p.stmt is AlterTableConstraintStatement || p.stmt is CreateIndexStatement
}

fn pg_restore_sequence_ddl(statement string, tokens []Token, dump_session bool) string {
	mut ascending := true
	for i in 2 .. tokens.len - 1 {
		if tokens[i].token == token_increment {
			next := if tokens[i + 1].token == token_by { i + 2 } else { i + 1 }
			if next < tokens.len {
				ascending = tokens[next].token != token_operator_minus
			}
		}
	}
	runes := statement.runes()
	mut sql_text := ''
	mut cursor := 0
	for i in 2 .. tokens.len - 1 {
		mut replacement := ''
		if database_keyword(tokens[i], 'CACHE') && tokens[i + 1].token == token_literal_number
			&& (tokens[i + 1].sym.v as string) == '1' {
			replacement = ' '
		} else if dump_session && tokens[i].token == token_no {
			// pg_dump uses NO MINVALUE/NO MAXVALUE for PostgreSQL's default
			// bounds, even when the source records that bound explicitly.
			if ascending && tokens[i + 1].token == token_minvalue {
				replacement = ' MINVALUE 1 '
			} else if !ascending && tokens[i + 1].token == token_maxvalue {
				replacement = ' MAXVALUE -1 '
			}
		}
		if replacement != '' {
			sql_text += runes[cursor..tokens[i - 1].end].string() + replacement
			cursor = tokens[i + 1].end
		}
	}
	return sql_text + runes[cursor..].string()
}

pub fn (mut conn Connection) pg_dump_view_references(definition ViewDefinition) ![]Identifier {
	previous := conn.current_schema
	conn.current_schema = definition.definition_schema
	defer {
		conn.current_schema = previous
	}
	prepared := conn.prepare_with_identifiers(definition.query, definition.pg_identifiers)!
	mut refs := []Identifier{}
	if prepared.stmt is QueryExpression {
		collect_view_query_references(prepared.stmt, conn, mut refs)!
	}
	return refs
}

fn pg_remove_tokens(statement string, start int, end int) string {
	runes := statement.runes()
	return runes[..start].string() + ' ' + runes[end..].string()
}

fn parse_pg_primary_key(tokens []Token) !AlterTableConstraintStatement {
	if tokens.len < 8 || tokens[0].token != token_alter || tokens[1].token != token_table {
		return AlterTableConstraintStatement{}
	}
	if !tokens.any(it.token == token_primary) {
		return AlterTableConstraintStatement{}
	}
	mut pos := 2
	mut table_name := pg_copy_identifier(tokens[pos])!
	pos++
	if tokens[pos].token == token_operator_period {
		table_name += '.' + pg_copy_identifier(tokens[pos + 1])!
		pos += 2
	}
	if tokens[pos].token != token_add {
		return AlterTableConstraintStatement{}
	}
	pos++
	mut constraint := ''
	if tokens[pos].token == token_constraint {
		constraint = new_column_identifier(pg_copy_identifier(tokens[pos + 1])!)!.sub_entity_name
		pos += 2
	}
	if pos + 2 >= tokens.len || tokens[pos].token != token_primary
		|| tokens[pos + 1].token != token_key || tokens[pos + 2].token != token_operator_left_paren {
		return AlterTableConstraintStatement{}
	}
	pos += 3
	mut columns := []string{}
	for pos < tokens.len {
		columns << new_column_identifier(pg_copy_identifier(tokens[pos])!)!.sub_entity_name
		pos++
		if pos == tokens.len - 1 && tokens[pos].token == token_operator_right_paren {
			return AlterTableConstraintStatement{
				table: new_table_identifier(table_name)!
				add:   TableConstraint{ name: constraint, columns: columns, primary: true }
			}
		}
		if pos >= tokens.len || tokens[pos].token != token_operator_comma { break }
		pos++
	}
	return sqlstate_42601('expected PRIMARY KEY column list')
}
