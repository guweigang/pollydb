module vsql

import time

enum AlterTableShapeKind {
	add_column
	drop_column
	rename_table
	rename_column
	set_not_null
	drop_not_null
	set_default
	set_type
}

struct AlterTableShapeStatement {
	table         Identifier
	kind          AlterTableShapeKind
	column        Identifier
	new_name      Identifier
	declaration   ColumnDeclaration
	default_value ColumnDefault
	new_type      Type
	has_using     bool
	cascade       bool
mut:
	using_expression string
}

fn (stmt AlterTableShapeStatement) execute(mut conn Connection, elapsed_parse time.Duration) !Result {
	timer := start_timer()
	name := conn.resolve_table_identifier(stmt.table, false)!
	mut catalog := conn.catalog()
	if mut backend := catalog.backend {
		table := catalog.lookup_table(name)!
		column := stmt.column.sub_entity_name
		match stmt.kind {
			.add_column {
				decl := stmt.declaration
				if decl.modifiers.any(it.primary) {
					return sqlstate_42601('the table already has a primary key')
				}
				if decl.column.typ.typ in [.is_decimal, .is_numeric] && decl.column.typ.size == 0 {
					return sqlstate_42601('a fixed-point column must specify a precision')
				}
				mut default_value := ColumnDefault{}
				for modifier in decl.modifiers {
					if value := modifier.default_value {
						if default_value.kind != .none {
							return sqlstate_42601('duplicate DEFAULT for column ${decl.column.name}')
						}
						default_value = value.coerce(decl.column, mut conn)!
					}
				}
				clock, offset := conn.sql_clock()
				backend.alter_table_add_column(table, Column{
					...decl.column
					not_null: decl.modifiers.any(it.not_null)
				}, default_value, clock, offset)!
				for modifier in decl.modifiers {
					if constraint := modifier.constraint {
						backend.alter_table_add_constraint(table, TableConstraint{
							...constraint
							columns:          [decl.column.name.sub_entity_name]
							pg_identifiers:   conn.pg_identifiers
							referenced_table: if constraint.referenced_table.entity_name == '' {
								constraint.referenced_table
							} else {
								conn.resolve_schema_identifier(constraint.referenced_table)!
							}
						})!
					}
				}
			}
			.drop_column {
				_ = table.column(column)!
				backend.alter_table_drop_column(table, column, stmt.cascade)!
			}
			.rename_table {
				new_name := Identifier{ ...name, entity_name: stmt.new_name.sub_entity_name }
				if _ := catalog.lookup_table(new_name) {
					return sqlstate_42p07(new_name.str())
				}
				if _ := catalog.lookup_view(new_name) {
					return sqlstate_42p07(new_name.str())
				}
				backend.alter_table_rename(table, new_name)!
			}
			.rename_column {
				_ = table.column(column)!
				backend.alter_table_rename_column(table, column, stmt.new_name.sub_entity_name)!
			}
			.set_type {
				definition := table.column(column)!
				if stmt.new_type.typ in [.is_decimal, .is_numeric] && stmt.new_type.size == 0 {
					return sqlstate_42601('a fixed-point column must specify a precision')
				}
				clock, offset := conn.sql_clock()
				backend.alter_table_set_type(table, Column{ ...definition, typ: stmt.new_type }, stmt.using_expression, clock,
					offset, conn.pg_identifiers)!
			}
			.set_default {
				definition := table.column(column)!
				backend.alter_table_set_default(table, column, stmt.default_value.coerce(definition,
					mut conn)!)!
			}
			.set_not_null, .drop_not_null {
				_ = table.column(column)!
				backend.alter_table_set_nullable(table, column, stmt.kind == .drop_not_null)!
			}
		}
		return new_result_msg('ALTER TABLE 1', elapsed_parse, timer.elapsed())
	}
	return error_with_code('ALTER TABLE requires an external storage backend', sqlstate_to_int('0A000'))
}
