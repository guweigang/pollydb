module storage

import encoding.hex
import vsql

pub fn (column ColumnDef) sql_type() vsql.Type {
	if column.sql_fixed_kind != .none {
		return fixed_sql_type(column)
	}
	if column.sql_temporal_kind != .none {
		return temporal_sql_type(column)
	}
	typ := match column.typ {
		.blob_ { vsql.SQLType.is_blob }
		.bool_ { vsql.SQLType.is_boolean }
		.f32_ { vsql.SQLType.is_real }
		.f64_ { vsql.SQLType.is_double_precision }
		.json_ { vsql.SQLType.is_jsonb }
		.i64_ {
			match column.integer_bits {
				16 { vsql.SQLType.is_smallint }
				32 { vsql.SQLType.is_integer }
				else { vsql.SQLType.is_bigint }
			}
		}
		else {
			if column.fixed_characters {
				vsql.SQLType.is_character
			} else {
				vsql.SQLType.is_varchar
			}
		}
	}
	pg_oid := if typ == .is_jsonb {
		3802
	} else if typ == .is_varchar && column.character_width == 0 {
		25
	} else {
		0
	}
	return vsql.Type{
		typ:    typ
		size:   column.character_width
		pg_oid: pg_oid
	}
}

pub fn (column ColumnDef) sql_scalar_value(value ColumnValue) !vsql.Value {
	typ := column.sql_type()
	return match value {
		NullValue { vsql.new_null_value(typ.typ) }
		bool { vsql.new_boolean_value(value) }
		i64 {
			match typ.typ {
				.is_smallint { vsql.new_smallint_value(i16(value)) }
				.is_integer { vsql.new_integer_value(int(value)) }
				else { vsql.new_bigint_value(value) }
			}
		}
		f64 {
			if column.typ == .f32_ {
				vsql.new_real_value(f32(value))
			} else {
				vsql.new_double_precision_value(value)
			}
		}
		string {
			if column.typ == .json_ {
				vsql.new_jsonb_value(value)!
			} else if column.sql_fixed_kind != .none {
				sql_value_from_fixed_text(value, column)!
			} else if column.sql_temporal_kind != .none {
				sql_value_from_temporal_text(value, column.sql_temporal_kind)!
			} else if column.fixed_characters {
				vsql.new_character_value(value)
			} else {
				mut v := vsql.new_varchar_value(value)
				if column.character_width == 0 {
					v.typ.pg_oid = 25
				}
				v
			}
		}
		[]u8 { vsql.new_varchar_value(hex.encode(value)) }
		BlobRef { error('SQL expression requires a loaded BLOB value') }
		MarkdownRef { error('SQL expression requires a loaded Markdown value') }
	}
}

fn fixed_sql_type(column ColumnDef) vsql.Type {
	return vsql.Type{
		typ:   if column.sql_fixed_kind == .decimal { .is_decimal } else { .is_numeric }
		size:  column.sql_fixed_precision
		scale: i16(column.sql_fixed_scale)
	}
}

fn sql_value_from_fixed_text(value string, column ColumnDef) !vsql.Value {
	TypedValueEncoder.validate(column, value)!
	return vsql.new_numeric_value(value).as_fixed_point(fixed_sql_type(column))
}

fn temporal_sql_type(column ColumnDef) vsql.Type {
	return vsql.Type{
		typ:  match column.sql_temporal_kind {
			.date { .is_date }
			.time { .is_time_without_time_zone }
			.time_with_time_zone { .is_time_with_time_zone }
			.timestamp { .is_timestamp_without_time_zone }
			.timestamp_with_time_zone { .is_timestamp_with_time_zone }
			.none { .is_varchar }
		}
		size: column.sql_temporal_precision
	}
}

fn sql_value_from_temporal_text(value string, kind SqlTemporalKind) !vsql.Value {
	return match kind {
		.date { vsql.new_date_value(value) }
		.time { vsql.new_time_value(value) }
		.time_with_time_zone { vsql.new_timetz_value(value) }
		.timestamp { vsql.new_timestamp_value(value) }
		.timestamp_with_time_zone { vsql.new_timestamptz_value(value) }
		.none { error('missing date or time type') }
	}
}
