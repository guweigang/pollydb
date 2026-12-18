module pollysql

import storage
import time
import vsql

fn (mut backend PollyBackend) native_column_default(column storage.ColumnDef, value vsql.ColumnDefault) !storage.ColumnDef {
	if column.typ == .blob_ && backend.local != none {
		return error_with_code('BLOB requires the PollyTree engine', vsql.sqlstate_to_int('0A000'))
	}
	if value.kind == .literal && column.typ == .blob_ {
		return error_with_code('BLOB literal defaults are unsupported', vsql.sqlstate_to_int('0A000'))
	}
	if value.kind == .literal {
		return column.with_sql_literal_default(backend.storage_value(value.value, column)!)
	}
	kind := match value.kind {
		.none { storage.SQLDefaultKind.none }
		.null_value { storage.SQLDefaultKind.null_value }
		.literal { storage.SQLDefaultKind.literal }
		.current_date { storage.SQLDefaultKind.current_date }
		.current_time { storage.SQLDefaultKind.current_time }
		.current_timestamp { storage.SQLDefaultKind.current_timestamp }
		.local_time { storage.SQLDefaultKind.local_time }
		.local_timestamp { storage.SQLDefaultKind.local_timestamp }
	}
	return column.with_sql_default(storage.SQLDefault{ kind: kind, precision: value.precision })
}

fn (mut backend PollyBackend) alter_table_set_default(table vsql.Table, name string, value vsql.ColumnDefault) ! {
	spec := backend.spec(table)!
	column := native_constraint_columns(spec, [name])![0]
	configured := backend.native_column_default(spec.table.column(column)!, value)!
	backend.tx.stage_sql_set_default(spec.name(), column, configured.sql_default)!
}

fn (backend PollyBackend) write_defaults(table vsql.Table, clock time.Time, offset i16) !map[string]vsql.Value {
	spec := backend.spec(table)!
	mut values := map[string]vsql.Value{}
	for i, column in spec.table.columns {
		value, found := column.sql_default_value(clock, offset)!
		if found {
			values[table.columns[i].name.sub_entity_name] = backend.sql_value(value, column)!
		}
	}
	return values
}
