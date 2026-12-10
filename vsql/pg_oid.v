module vsql

import strconv

// PostgreSQL stores OIDs as unsigned four-byte integers. Older signed integer
// spellings are accepted for int2, int4 and text, but not for bigint.
fn cast_pg_oid(value Value) !Value {
	if value.is_null {
		return Value{ typ: pg_oid_type, is_null: true }
	}
	mut number := i64(0)
	match value.typ.typ {
		.is_smallint, .is_integer {
			number = i64(u32(value.int_value()))
		}
		.is_bigint {
			number = value.int_value()
		}
		.is_character, .is_varchar {
			number = parse_pg_oid(value.string_value())!
		}
		else {
			return error_with_code('cannot cast type ${value.typ} to oid', sqlstate_to_int('42846'))
		}
	}
	if number < 0 || number > i64(max_u32) {
		return sqlstate_22003()
	}
	return Value{ typ: pg_oid_type, v: InternalValue{ int_value: number } }
}

fn parse_pg_oid(source string) !i64 {
	text := source.trim_space()
	negative := text.starts_with('-')
	digits := if text.starts_with('+') || negative { text[1..] } else { text }
	invalid := error_with_code('invalid input syntax for type oid: "${source}"',
		sqlstate_to_int('22P02'))
	if digits.contains('_') || digits.to_lower_ascii().starts_with('0b')
		|| digits.to_lower_ascii().starts_with('0o') {
		return invalid
	}
	magnitude, status := strconv.common_parse_uint2(digits, 0, 64)
	if status == -3 {
		return sqlstate_22003()
	}
	if status != 0 {
		return invalid
	}
	if negative {
		if magnitude > u64(2147483648) {
			return sqlstate_22003()
		}
		return i64(u32(-i64(magnitude)))
	}
	if magnitude > u64(max_u32) {
		return sqlstate_22003()
	}
	return i64(magnitude)
}
