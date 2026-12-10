module pollysql

import storage
import time
import vsql

fn (mut backend PollyBackend) alter_table_rename(table vsql.Table, name vsql.Identifier) ! {
	spec := backend.spec(table)!
	backend.tx.stage_sql_rename_table(spec.name(), name.schema_name, name.entity_name,
		sql_column_names(spec))!
}

fn (mut backend PollyBackend) alter_table_add_column(table vsql.Table, column vsql.Column, value vsql.ColumnDefault, now time.Time, offset i16) ! {
	spec := backend.spec(table)!
	if column.name.sub_entity_name in sql_column_names(spec) {
		return duplicate_column(column.name.sub_entity_name)
	}
	native := backend.native_column_default(native_column_definition(column, false)!, value)!
	backfill, _ := native.sql_default_value(now, offset)!
	backend.tx.stage_sql_add_column(spec.name(), native, sql_column_names(spec), backfill)!
}

fn (mut backend PollyBackend) alter_table_drop_column(table vsql.Table, column string, cascade bool) ! {
	spec := backend.spec(table)!
	native := native_constraint_columns(spec, [column])![0]
	backend.tx.stage_sql_drop_column(backend.db, spec.name(), native, sql_column_names(spec),
		cascade, storage.ChunkConfig.default())!
}

fn (mut backend PollyBackend) alter_table_rename_column(table vsql.Table, column string, name string) ! {
	spec := backend.spec(table)!
	if name in sql_column_names(spec) {
		return duplicate_column(name)
	}
	native := native_constraint_columns(spec, [column])![0]
	backend.tx.stage_sql_rename_column(backend.db, spec.name(), native, name,
		sql_column_names(spec))!
}

fn (mut backend PollyBackend) alter_table_set_nullable(table vsql.Table, column string, nullable bool) ! {
	spec := backend.spec(table)!
	native := native_constraint_columns(spec, [column])![0]
	backend.tx.stage_sql_set_nullable(spec.name(), native, sql_column_names(spec), nullable)!
}

fn duplicate_column(column string) IError {
	return error_with_code('column already exists: ${column}', vsql.sqlstate_to_int('42701'))
}

fn (mut backend PollyBackend) alter_table_set_type(table vsql.Table, definition vsql.Column, expression string, clock time.Time, offset i16, pg_identifiers bool) ! {
	spec := backend.spec(table)!
	physical := native_constraint_columns(spec, [definition.name.sub_entity_name])![0]
	column := native_column_definition(vsql.Column{
		...definition
		name: vsql.Identifier{ sub_entity_name: physical }
	}, physical in spec.table.primary_key)!
	backend.tx.stage_sql_set_type(backend.db, spec.name(), column, sql_column_names(spec), table.name,
		expression, clock, offset, pg_identifiers)!
}
