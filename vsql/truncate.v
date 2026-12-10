module vsql

fn parse_truncate_table(tokens []Token) !DeleteStatementSearched {
	mut i := 1
	if i < tokens.len && tokens[i].token == token_table {
		i++
	}
	if i < tokens.len && tokens[i].token == token_only {
		i++
	}
	if i == tokens.len {
		return sqlstate_42601('expected table name after TRUNCATE')
	}
	mut name := pg_copy_identifier(tokens[i])!
	i++
	if i + 1 < tokens.len && tokens[i].token == token_operator_period {
		name += '.' + pg_copy_identifier(tokens[i + 1])!
		i += 2
	}
	if i != tokens.len {
		return error_with_code('TRUNCATE supports one table with RESTRICT semantics and continuing sequences',
			sqlstate_to_int('0A000'))
	}
	return DeleteStatementSearched{ table_name: new_table_identifier(name)!, truncate: true }
}
