module vsql

// Existing catalogs use uppercase storage keys for ordinary SQL names. Keep
// those keys stable, including in saved snapshots and index references.
// A NUL prefix distinguishes an explicitly uppercase PostgreSQL name from
// the legacy key for its lowercase counterpart. PostgreSQL disallows NUL in
// SQL names, so the prefix cannot be supplied as part of a PostgreSQL name.
const pg_exact_name_prefix = '\x00'

fn pg_legacy_identifier(name string) bool {
	return name.len > 0 && is_identifier_char(rune(name[0]), false)
		&& name.bytes().all(is_identifier_char(rune(it), true))
}

// pg_identifier_label decodes storage names for PostgreSQL clients.
pub fn pg_identifier_label(name string) string {
	if name.starts_with(pg_exact_name_prefix) {
		return name[1..]
	}
	if pg_legacy_identifier(name) && name == name.to_upper_ascii() {
		return name.to_lower_ascii()
	}
	return name
}

fn (conn &Connection) pg_previous_identifier(name string) string {
	if conn.pg_identifiers && pg_legacy_identifier(name) && name == name.to_upper_ascii() {
		return name.to_lower_ascii()
	}
	if conn.pg_identifiers && pg_legacy_identifier(name) && name == name.to_lower_ascii() {
		return name.to_upper_ascii()
	}
	return name
}

fn pg_identifier_spelling(raw string) !string {
	quoted := raw.starts_with('"')
	mut name := if quoted {
		word, _ := read_delimited_sql(raw.runes(), 0, `"`)!
		word
	} else {
		raw.to_lower_ascii()
	}
	if name == '' || name.contains(pg_exact_name_prefix) {
		return sqlstate_42601('invalid PostgreSQL identifier')
	}
	// PostgreSQL's default NAMEDATALEN is 64, including the terminator.
	if name.len > 63 {
		mut end := 63
		for name[end] & 0xc0 == 0x80 {
			end--
		}
		name = name[..end]
	}
	if pg_legacy_identifier(name) {
		upper := name.to_upper_ascii()
		if name == name.to_lower_ascii() {
			// Ordinary ASCII identifiers already use the legacy spelling.
			return if quoted { upper } else { raw[..name.len] }
		}
		if name == upper {
			name = pg_exact_name_prefix + name
		}
	}
	return requote_identifier(name)
}

fn pg_identifier_tokens(input []Token) ![]Token {
	mut tokens := input.clone()
	for i, token in tokens {
		if token.sym.v is IdentifierChain {
			raw := token.sym.v.identifier
			tokens[i] = Token{
				...token
				sym: YYSymType{
					...token.sym
					v: IdentifierChain{ identifier: pg_identifier_spelling(raw)! }
				}
			}
		}
	}
	return tokens
}

fn new_pg_table_identifier(raw string) !Identifier {
	tokens, _ := tokenize_sql(raw, false, true)!
	mut parts := []string{}
	for token in pg_identifier_tokens(tokens)! {
		parts << if token.token == token_operator_period {
			'.'
		} else {
			pg_copy_identifier(token)!
		}
	}
	return new_table_identifier(parts.join(''))
}
