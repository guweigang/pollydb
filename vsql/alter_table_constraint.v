module vsql

import time

struct AlterTableConstraintStatement {
	table   Identifier
	add     ?TableConstraint
	drop    string
	cascade bool
}

fn (stmt AlterTableConstraintStatement) execute(mut conn Connection, elapsed_parse time.Duration) !Result {
	timer := start_timer()
	name := conn.resolve_table_identifier(stmt.table, false)!
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		table := catalog.lookup_table(name)!
		if constraint := stmt.add {
			definition := if constraint.referenced_table.entity_name == '' {
				constraint
			} else {
				TableConstraint{
					...constraint
					referenced_table: conn.resolve_schema_identifier(constraint.referenced_table)!
				}
			}
			backend.alter_table_add_constraint(table, TableConstraint{
				...definition
				pg_identifiers: conn.pg_identifiers
			})!
		} else {
			backend.alter_table_drop_constraint(table, stmt.drop, stmt.cascade)!
		}
		return new_result_msg('ALTER TABLE 1', elapsed_parse, timer.elapsed())
	}
	return error_with_code('constraint DDL requires an external storage backend', sqlstate_to_int('0A000'))
}
