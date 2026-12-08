module storage

import time

const sql_defaults_extension = 'sql_column_defaults_v1'

pub enum SQLDefaultKind {
	none
	null_value
	literal
	current_date
	current_time
	current_timestamp
	local_time
	local_timestamp
}

pub struct SQLDefault {
pub:
	kind      SQLDefaultKind
	precision int
	encoded   []u8
}

pub fn (column ColumnDef) with_sql_literal_default(value ColumnValue) !ColumnDef {
	if value is NullValue {
		return column.with_sql_default(SQLDefault{ kind: .null_value })
	}
	TypedValueEncoder.validate(column, value)!
	return column.with_sql_default(SQLDefault{
		kind:    .literal
		encoded: TypedValueEncoder.encode_value(value, column.typ)!
	})
}

pub fn (column ColumnDef) with_sql_default(default_value SQLDefault) !ColumnDef {
	if default_value.precision < 0 || default_value.precision > 6 {
		return sql_constraint_error('42601', 'default precision on ${column.name} must be between 0 and 6')
	}
	compatible := match default_value.kind {
		.none, .null_value { true }
		.literal {
			value := TypedValueEncoder.decode_value(default_value.encoded, column.typ)!
			TypedValueEncoder.validate(column, value)!
			true
		}
		.current_date { column.sql_temporal_kind == .date }
		.current_time, .local_time { column.sql_temporal_kind in [.time, .time_with_time_zone] }
		.current_timestamp, .local_timestamp {
			column.sql_temporal_kind in [.timestamp, .timestamp_with_time_zone]
				|| column.typ == .datetime_
		}
	}
	if !compatible {
		return sql_constraint_error('42804', 'default is incompatible with column ${column.name}')
	}
	return ColumnDef{ ...column, sql_default: default_value }
}

pub fn (column ColumnDef) sql_default_value(clock time.Time, offset i16) !(ColumnValue, bool) {
	value := column.sql_default
	match value.kind {
		.none {
			if column.default_current_timestamp || column.auto_update_current_timestamp {
				return ColumnValue(time.unix(clock.local_unix() - i64(offset) * 60)
					.add(time.Duration(clock.nanosecond)).format_rfc3339_micro()), true
			}
			return ColumnValue(NullValue{}), false
		}
		.null_value {
			return ColumnValue(NullValue{}), true
		}
		.literal {
			return TypedValueEncoder.decode_value(value.encoded, column.typ)!, true
		}
		.current_date {
			return ColumnValue(clock.strftime('%Y-%m-%d')), true
		}
		else {
			return ColumnValue(column.sql_clock_default(clock, offset)), true
		}
	}
}

fn (column ColumnDef) sql_clock_default(clock time.Time, offset i16) string {
	mut text := if column.sql_default.kind in [.current_time, .local_time] {
		clock.strftime('%H:%M:%S')
	} else {
		clock.strftime('%Y-%m-%d %H:%M:%S')
	}
	if column.typ == .datetime_ {
		// The legacy native datetime codec stores an actual UTC instant.
		utc := time.unix(clock.local_unix() - i64(offset) * 60)
		mut nanos := clock.nanosecond
		for _ in column.sql_default.precision .. 9 {
			nanos /= 10
		}
		for _ in column.sql_default.precision .. 9 {
			nanos *= 10
		}
		return utc.add(time.Duration(nanos)).format_rfc3339_micro()
	}
	if column.sql_temporal_precision > 0 {
		micro := '000000' + (clock.nanosecond / 1000).str()
		precision := if column.sql_default.precision < column.sql_temporal_precision {
			column.sql_default.precision
		} else {
			column.sql_temporal_precision
		}
		text += '.' + micro[micro.len - 6..micro.len - 6 + precision]
		text += '0'.repeat(column.sql_temporal_precision - precision)
	}
	if column.sql_temporal_kind in [.time_with_time_zone, .timestamp_with_time_zone] {
		absolute := if offset < 0 { -int(offset) } else { int(offset) }
		sign := if offset < 0 { '-' } else { '+' }
		hour := (absolute / 60).str()
		minute := (absolute % 60).str()
		text += sign + '0'.repeat(2 - hour.len) + hour + ':' + '0'.repeat(2 - minute.len) + minute
	}
	return text
}

pub fn (mut session TransactionSession) stage_sql_set_default(table_name string, name string, default_value SQLDefault) ! {
	spec := session.table_spec(table_name)!
	old := spec.table.column(name)!
	new := old.with_sql_default(default_value)!
	// An explicit SQL change replaces the native creation default. The native
	// auto-update policy still applies to updates.
	column := ColumnDef{ ...new, default_current_timestamp: false }
	table := TableDef{
		...spec.table
		columns: spec.table.columns.map(if it.name == name { column } else { it })
	}
	session.replace_staged_table_spec(TypedTableSpec{ ...spec, table: table },
		session.working_set.tx.current_tree())!
}
