module pollysql

import storage
import vsql

fn (mut backend PollyBackend) stage_constraints(table_name string, sql_name vsql.Identifier, definitions []vsql.TableConstraint) ! {
	spec := backend.tx.table_spec(table_name)!
	mut constraints := []storage.SQLConstraint{cap: definitions.len}
	for definition in definitions {
		mut name := definition.name
		if definition.check_expression != '' {
			if name == '' {
				base := if definition.columns.len > 0 {
					definition.columns.join('_') + '_CHECK'
				} else {
					'CHECK'
				}
				name = base
				used := backend.tx.sql_constraints(table_name).map(it.name)
				for suffix := 2; name in used || constraints.any(it.name == name); suffix++ {
					name = '${base}_${suffix}'
				}
			}
			constraints << storage.new_sql_check(spec.table, name, definition.check_expression,
				sql_column_names(spec), sql_name, definition.pg_identifiers)!
			continue
		}
		columns := native_constraint_columns(spec, definition.columns)!
		if name == '' {
			suffix := if definition.referenced_table.entity_name == '' { 'KEY' } else { 'FKEY' }
			name = definition.columns.join('_') + '_' + suffix
		}
		if definition.referenced_table.entity_name == '' {
			constraints << storage.SQLConstraint{
				name:    name
				columns: columns
			}
			continue
		}
		parent := backend.spec(vsql.Table{ name: definition.referenced_table }) or {
			return error_with_code('referenced table does not exist: ${definition.referenced_table}',
				vsql.sqlstate_to_int('42P01'))
		}
		target_columns := if definition.referenced_columns.len == 0 {
			parent.table.primary_key
		} else {
			native_constraint_columns(parent, definition.referenced_columns)!
		}
		constraints << storage.SQLConstraint{
			name:               name
			columns:            columns
			referenced_table:   parent.name()
			referenced_columns: target_columns
			on_delete:          storage_referential_action(definition.on_delete)
			on_update:          storage_referential_action(definition.on_update)
		}
	}
	backend.tx.stage_sql_constraints(table_name, constraints)!
}

fn native_constraint_columns(spec storage.TypedTableSpec, columns []string) ![]string {
	names := sql_column_names(spec)
	mut result := []string{cap: columns.len}
	for column in columns {
		mut found := false
		for i, visible in names {
			if visible == column {
				result << spec.table.columns[i].name
				found = true
				break
			}
		}
		if !found {
			return error_with_code('referenced column does not exist: ${column}',
				vsql.sqlstate_to_int('42703'))
		}
	}
	return result
}

fn (mut backend PollyBackend) alter_table_add_constraint(table vsql.Table, constraint vsql.TableConstraint) ! {
	spec := backend.spec(table)!
	if constraint.primary {
		columns := native_constraint_columns(spec, constraint.columns)!
		name := if constraint.name == '' { table.primary_constraint_name() } else { constraint.name }
		backend.tx.stage_sql_primary_key(spec.name(), name, columns)!
		return
	}
	backend.stage_constraints(spec.name(), table.name, [constraint])!
}

fn (mut backend PollyBackend) alter_table_drop_constraint(table vsql.Table, name string, cascade bool) ! {
	spec := backend.spec(table)!
	backend.tx.stage_drop_sql_constraint(spec.name(), name, cascade)!
}

fn storage_referential_action(action vsql.ReferentialAction) storage.SQLReferentialAction {
	return match action {
		.no_action { .no_action }
		.restrict { .restrict }
		.cascade { .cascade }
		.set_null { .set_null }
		.set_default { .set_default }
	}
}
