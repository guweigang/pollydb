module vsql

// ISO/IEC 9075-2:2016(E), 6.14, <next value expression>
//
// Return the next value of a sequence generator.

// NextValueExpression for "NEXT VALUE FOR <sequence generator name>"
struct NextValueExpression {
	name Identifier
}

fn (e NextValueExpression) pstr(params map[string]Value) string {
	return 'NEXT VALUE FOR ${e.name}'
}

fn (e NextValueExpression) compile(mut c Compiler) !CompileResult {
	if c.check_expression {
		return sqlstate_42601('CHECK does not allow sequences')
	}
	name := c.conn.resolve_catalog_identifier(e.name)!
	mut catalog := c.conn.catalogs[name.catalog_name] or {
		return sqlstate_3d000(name.catalog_name)
	}
	return CompileResult{
		run:          fn [name, mut catalog] (mut conn Connection, data Row, params map[string]Value) !Value {
			if conn.pg_read_only {
				return error_with_code('cannot advance a sequence in a read-only transaction',
					sqlstate_to_int('25006'))
			}
			next := if mut backend := catalog.backend {
				backend.next_sequence_value(name)!
			} else {
				catalog.storage.sequence_next_value(name)!
			}

			return new_bigint_value(next)
		}
		typ:          new_type(if catalog.backend != none { 'BIGINT' } else { 'INTEGER' }, 0, 0)
		contains_agg: false
	}
}

fn (e NextValueExpression) resolve_identifiers(conn &Connection, tables map[string]Table) !NextValueExpression {
	return NextValueExpression{conn.resolve_identifier(e.name)}
}
