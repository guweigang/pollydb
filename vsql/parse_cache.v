module vsql

// SqlParse holds syntax only. Inference, catalog lookups and access checks
// use the current connection when a prepared statement is used.
struct SqlParse {
	stmt            Stmt
	explain         bool
	parameter_count int
}

fn (mut conn Connection) prepare_cached(source string, pg_parameters bool, pg_identifiers bool) !(PreparedStmt, int) {
	cacheable := source.len <= 32 * 1024
	mode := if pg_parameters {
		'p'
	} else if pg_identifiers {
		'i'
	} else {
		's'
	}
	key := if cacheable { mode + source } else { '' }
	if cacheable {
		if parsed := conn.parse_cache.get(key) {
			return PreparedStmt{parsed.stmt, map[string]Value{}, parsed.explain, &conn, 0}, parsed.parameter_count
		}
	}
	tokens, count := tokenize_sql(source, pg_parameters, pg_identifiers)!
	prepared := conn.prepare_tokens(tokens, source, pg_identifiers)!
	if cacheable && prepared.stmt !is SecurityStatement {
		conn.parse_cache.put(key, SqlParse{prepared.stmt, prepared.explain, count})
	}
	return prepared, count
}
