module storage

import time
import vsql

pub enum SqlTemporalKind {
	none
	date
	time
	time_with_time_zone
	timestamp
	timestamp_with_time_zone
}

pub fn (column ColumnDef) with_sql_temporal(kind SqlTemporalKind, precision int) !ColumnDef {
	typed := ColumnDef{
		...column
		sql_temporal_kind:      kind
		sql_temporal_precision: precision
	}
	typed.validate_sql_temporal_definition()!
	return typed
}

fn (column ColumnDef) validate_sql_temporal_definition() ! {
	if column.sql_temporal_kind == .none {
		if column.sql_temporal_precision != 0 {
			return error('column ${column.name} has precision without a SQL date or time type')
		}
		return
	}
	if column.typ != .string_ || column.character_width != 0 || column.sql_fixed_kind != .none
		|| column.sql_temporal_precision < 0 || column.sql_temporal_precision > 6
		|| (column.sql_temporal_kind == .date && column.sql_temporal_precision != 0) {
		return error('invalid SQL date or time definition for column ${column.name}')
	}
}

pub fn parse_sql_temporal_kind(name string) !SqlTemporalKind {
	return match name {
		'', 'none' { .none }
		'date' { .date }
		'time' { .time }
		'time_with_time_zone' { .time_with_time_zone }
		'timestamp' { .timestamp }
		'timestamp_with_time_zone' { .timestamp_with_time_zone }
		else { error('invalid SQL date or time type: ${name}') }
	}
}

fn valid_sql_date(value string) bool {
	if value.len != 10 || value[4] != `-` || value[7] != `-`
		|| !ascii_decimal_digits(value[..4]) || !ascii_decimal_digits(value[5..7])
		|| !ascii_decimal_digits(value[8..]) {
		return false
	}
	year := value[..4].int()
	month := value[5..7].int()
	day := value[8..].int()
	max_day := time.days_in_month(month, year) or { return false }
	return year > 0 && day >= 1 && day <= max_day
}

fn valid_sql_clock(value string, precision int, zoned bool, clock_only bool) bool {
	fraction_end := 8 + if precision > 0 { precision + 1 } else { 0 }
	if value.len < fraction_end || (!zoned && value.len != fraction_end)
		|| value[2] != `:` || value[5] != `:`
		|| !ascii_decimal_digits(value[..2]) || !ascii_decimal_digits(value[3..5])
		|| !ascii_decimal_digits(value[6..8]) || value[..2].int() > 24
		|| value[3..5].int() > 59 || value[6..8].int() > 59 {
		return false
	}
	if precision > 0 && (value[8] != `.` || !ascii_decimal_digits(value[9..fraction_end])) {
		return false
	}
	if value.starts_with('24:') && (!clock_only || !value[2..fraction_end].bytes().all(it in [`:`, `.`, `0`])) {
		return false
	}
	if zoned {
		offset := value[fraction_end..]
		if clock_only {
			if offset.len !in [6, 9] || offset[3] != `:` || (offset.len == 9 && offset[6] != `:`) {
				return false
			}
			vsql.parse_sql_timetz_offset(offset) or { return false }
		} else {
			vsql.parse_sql_time_zone_offset(offset) or { return false }
		}
	}
	return true
}

fn (column ColumnDef) validate_sql_temporal_value(value string) ! {
	if value in ['-infinity', 'infinity'] && column.sql_temporal_kind in [.date, .timestamp, .timestamp_with_time_zone] {
		return
	}
	valid := match column.sql_temporal_kind {
		.none { true }
		.date { valid_sql_date(value) }
		.time, .time_with_time_zone {
			valid_sql_clock(value, column.sql_temporal_precision,
				column.sql_temporal_kind == .time_with_time_zone, true)
		}
		.timestamp, .timestamp_with_time_zone {
			value.len > 11 && value[10] == ` ` && valid_sql_date(value[..10])
				&& valid_sql_clock(value[11..], column.sql_temporal_precision,
					column.sql_temporal_kind == .timestamp_with_time_zone, false)
		}
	}
	if !valid {
		return error('invalid ${column.sql_temporal_kind} value for column ${column.name}: ${value}')
	}
}
