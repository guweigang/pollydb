module vsql

import time

// ISO/IEC 9075-2:2016(E), 11.3, <table definition>
//
// Define a persistent base table, a created local temporary table, or a global
// temporary table.

type TableElement = ColumnDeclaration | TableConstraint | UniqueConstraintDefinition

struct TableDefinition {
	table_name     Identifier
	table_elements []TableElement
	if_not_exists bool
}

struct ColumnDeclaration {
	column    Column
	modifiers []ColumnModifier
}

struct ColumnModifier {
	not_null      bool
	primary       bool
	constraint    ?TableConstraint
	default_value ?ColumnDefault
}

pub enum ReferentialAction {
	no_action
	restrict
	cascade
	set_null
	set_default
}

fn referential_action(action string) ReferentialAction {
	return match action {
		'RESTRICT' { .restrict }
		'CASCADE' { .cascade }
		'SET NULL' { .set_null }
		'SET DEFAULT' { .set_default }
		else { .no_action }
	}
}

pub struct TableConstraint {
pub:
	primary bool
	name               string
	columns            []string
	referenced_table   Identifier
	referenced_columns []string
	check_expression   string
	pg_identifiers     bool
	on_delete          ReferentialAction
	on_update          ReferentialAction
}

fn (stmt TableDefinition) columns() Columns {
	mut columns := []Column{}
	for element in stmt.table_elements {
		if element is ColumnDeclaration {
			columns << Column{
				...element.column
				not_null: element.modifiers.any(it.not_null || it.primary)
			}
		}
	}
	return columns
}

// TODO(elliotchance): A table is allowed to have zero columns.

fn (stmt TableDefinition) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()

	mut catalog := conn.catalog()
	mut table_name := conn.resolve_schema_identifier(stmt.table_name)!
	existing_name := conn.pg_catalog_relation_name(catalog, table_name)!
	table_exists := if _ := catalog.lookup_table(existing_name) {
		true
	} else {
		if err.code() != sqlstate_to_int('42P01') {
			return err
		}
		false
	}
	view_exists := if _ := catalog.lookup_view(existing_name) { true } else { false }
	if table_exists || view_exists {
		if stmt.if_not_exists {
			return new_result_msg('CREATE TABLE 0', elapsed_parse, t.elapsed())
		}
		return sqlstate_42p07(table_name.str())
	}

	mut columns := []Column{}
	mut primary := [][]Identifier{}
	mut constraints := []TableConstraint{}
	mut defaults := map[string]ColumnDefault{}
	for element in stmt.table_elements {
		match element {
			ColumnDeclaration {
				column := element.column
				if (column.typ.typ == .is_numeric || column.typ.typ == .is_decimal)
					&& column.typ.size == 0 {
					return sqlstate_42601('column ${column.name.sub_entity_name}: ${column.typ.typ} must specify a size')
				}
				mut not_null := false
				for modifier in element.modifiers {
					not_null = not_null || modifier.not_null
					if value := modifier.default_value {
						name := column.name.sub_entity_name
						if name in defaults {
							return sqlstate_42601('duplicate DEFAULT for column ${name}')
						}
						defaults[name] = value.coerce(column, mut conn)!
					}
					if modifier.primary {
						primary << [column.name]
					}
					if constraint := modifier.constraint {
						constraints << TableConstraint{ ...constraint, columns: [column.name.sub_entity_name] }
					}
				}
				columns << Column{
					name:     Identifier{ ...table_name, sub_entity_name: column.name.sub_entity_name }
					typ:      column.typ
					not_null: not_null
				}
			}
			UniqueConstraintDefinition { primary << element.columns }
			TableConstraint { constraints << element }
		}
	}
	if primary.len > 1 {
		return sqlstate_42601('only one PRIMARY KEY can be defined')
	}
	mut primary_key := []string{}
	for name in primary[0] or { []Identifier{} } {
		if catalog.backend == none && primary_key.len > 0 {
			return sqlstate_42601('PRIMARY KEY only supports one column')
		}
		column := columns.filter(it.name.sub_entity_name == name.sub_entity_name)[0] or {
			return sqlstate_42601('unknown column ${name} in PRIMARY KEY')
		}
		match column.typ.typ {
			.is_smallint, .is_integer, .is_bigint {}
			.is_boolean, .is_character, .is_varchar {
				if catalog.backend == none {
					return sqlstate_42601('PRIMARY KEY does not support ${column.typ}')
				}
			}
			else { return sqlstate_42601('PRIMARY KEY does not support ${column.typ}') }
		}
		primary_key << name.sub_entity_name
	}
	for mut constraint in constraints {
		if constraint.check_expression != '' {
			constraint = TableConstraint{ ...constraint, pg_identifiers: conn.pg_identifiers }
		}
		if constraint.referenced_table.entity_name != '' {
			constraint = TableConstraint{
				...constraint
				referenced_table: conn.resolve_schema_identifier(constraint.referenced_table)!
			}
		}
	}

	if mut backend := catalog.backend {
		backend.create_table(Table{
			name:            table_name
			columns:         columns
			primary_key:     primary_key
			constraints:     constraints
			column_defaults: defaults
		})!
	} else {
		if constraints.len > 0 || defaults.len > 0 {
			return error_with_code('UNIQUE, CHECK, FOREIGN KEY and DEFAULT require an external storage backend', sqlstate_to_int('0A000'))
		}
		catalog.storage.create_table(table_name, columns, primary_key)!
	}

	return new_result_msg('CREATE TABLE 1', elapsed_parse, t.elapsed())
}

fn (stmt TableDefinition) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	return sqlstate_42601('Cannot EXPLAIN CREATE TABLE')
}
