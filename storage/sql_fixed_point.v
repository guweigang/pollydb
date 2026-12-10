module storage

pub enum SqlFixedKind {
	none
	decimal
	numeric
}

pub fn parse_sql_fixed_kind(name string) !SqlFixedKind {
	return match name {
		'', 'none' { .none }
		'decimal' { .decimal }
		'numeric' { .numeric }
		else { error('invalid SQL fixed-point type: ${name}') }
	}
}

pub fn (column ColumnDef) with_sql_fixed_point(kind SqlFixedKind, precision int, scale int) !ColumnDef {
	typed := ColumnDef{
		...column
		sql_fixed_kind:      kind
		sql_fixed_precision: precision
		sql_fixed_scale:     scale
	}
	typed.validate_sql_fixed_definition()!
	return typed
}

fn (column ColumnDef) validate_sql_fixed_definition() ! {
	if column.sql_fixed_kind == .none {
		if column.sql_fixed_precision != 0 || column.sql_fixed_scale != 0 {
			return error('column ${column.name} has precision or scale without a fixed-point type')
		}
		return
	}
	if column.typ != .string_ || column.character_width != 0 || column.sql_temporal_kind != .none
		|| column.sql_fixed_precision <= 0 || column.sql_fixed_precision > max_i32
		|| column.sql_fixed_scale < 0 || column.sql_fixed_scale > 32766
		|| column.sql_fixed_scale > column.sql_fixed_precision {
		return error('invalid SQL fixed-point definition for column ${column.name}')
	}
}

fn (column ColumnDef) validate_sql_fixed_value(value string) ! {
	negative := value.starts_with('-')
	number := if negative { value[1..] } else { value }
	if number.len == 0 {
		return error('missing fixed-point value for column ${column.name}')
	}
	parts := number.split_nth('.', 2)
	integer := parts[0]
	fraction := if parts.len == 2 { parts[1] } else { '' }
	if integer.len == 0 || (integer.len > 1 && integer[0] == `0`)
		|| !ascii_decimal_digits(integer) || !ascii_decimal_digits(fraction)
		|| (parts.len == 2) != (column.sql_fixed_scale > 0)
		|| fraction.len != column.sql_fixed_scale
		|| (negative && integer == '0' && fraction.trim('0') == '') {
		return error('invalid fixed-point value for column ${column.name}: ${value}')
	}
	integer_digits := if integer == '0' { 0 } else { integer.len }
	if integer_digits > column.sql_fixed_precision - column.sql_fixed_scale {
		return error_with_code('numeric value out of range for column ${column.name}', 22003)
	}
}

fn ascii_decimal_digits(value string) bool {
	return value.bytes().all(it >= `0` && it <= `9`)
}
