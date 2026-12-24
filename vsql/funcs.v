// funcs.v registers all the inbuilt SQL functions.

module vsql

struct Func {
	name        string
	arg_types   []Type
	is_agg      bool
	func        fn ([]Value) !Value @[required]
	return_type Type
}

pub struct CatalogRoutine {
pub:
	schema string
	name string
	args []Type
	result Type
	aggregate bool
}

// catalog_routines exposes registered signatures, including overloads.
pub fn (conn &Connection) catalog_routines() []CatalogRoutine {
	mut routines := []CatalogRoutine{cap: conn.funcs.len}
	for i, routine in conn.funcs {
		parts := routine.name.split('.')
		name := parts.last()
		schema := if parts.len > 1 {
			parts[parts.len - 2]
		} else if i < conn.builtin_func_count || conn.funcs.any(it.name == 'PG_CATALOG.${name}'
			&& it.arg_types == routine.arg_types) {
			'PG_CATALOG'
		} else {
			default_schema_name
		}
		entry := CatalogRoutine{
			schema: schema
			name: name
			args: routine.arg_types
			result: routine.return_type
			aggregate: routine.is_agg
		}
		if entry !in routines {
			routines << entry
		}
	}
	return routines
}

fn register_builtin_funcs(mut conn Connection) ! {
	double_precision := Type{typ: SQLType.is_double_precision, size: 0, scale: 0, not_null: false}
	integer := Type{typ: SQLType.is_integer, size: 0, scale: 0, not_null: false}
	varchar := Type{typ: SQLType.is_varchar, size: 0, scale: 0, not_null: false}
	numeric := Type{typ: SQLType.is_numeric, size: 0, scale: 0, not_null: false}
	boolean := Type{typ: SQLType.is_boolean, size: 0, scale: 0, not_null: false}

	// Scalar functions.
	conn.register_func(Func{'JSONB_TYPEOF', [pg_jsonb_type], false, func_jsonb_typeof, pg_text_type})!
	conn.register_func(Func{'PG_CATALOG.JSONB_TYPEOF', [pg_jsonb_type], false, func_jsonb_typeof, pg_text_type})!
	conn.register_func(Func{'JSONB_SET', [pg_jsonb_type, pg_text_array_type, pg_jsonb_type], false, func_jsonb_set_3, pg_jsonb_type})!
	conn.register_func(Func{'PG_CATALOG.JSONB_SET', [pg_jsonb_type, pg_text_array_type, pg_jsonb_type], false, func_jsonb_set_3, pg_jsonb_type})!
	conn.register_func(Func{'JSONB_SET', [pg_jsonb_type, pg_text_array_type, pg_jsonb_type, boolean], false, func_jsonb_set_4, pg_jsonb_type})!
	conn.register_func(Func{'PG_CATALOG.JSONB_SET', [pg_jsonb_type, pg_text_array_type, pg_jsonb_type, boolean], false, func_jsonb_set_4, pg_jsonb_type})!
	conn.register_func(Func{'ABS', [double_precision], false, func_abs, double_precision})!
	conn.register_func(Func{'ABS', [numeric], false, func_abs_numeric, numeric})!
	conn.register_func(Func{'ACOS', [double_precision], false, func_acos, double_precision})!
	conn.register_func(Func{'ASIN', [double_precision], false, func_asin, double_precision})!
	conn.register_func(Func{'ATAN', [double_precision], false, func_atan, double_precision})!
	conn.register_func(Func{'CEIL', [double_precision], false, func_ceil, double_precision})!
	conn.register_func(Func{'CEIL', [numeric], false, func_ceil_numeric, numeric})!
	conn.register_func(Func{'CEILING', [double_precision], false, func_ceil, double_precision})!
	conn.register_func(Func{'CEILING', [numeric], false, func_ceil_numeric, numeric})!
	conn.register_func(Func{'CHARACTER_LENGTH', [varchar], false, func_char_length, integer})!
	conn.register_func(Func{'CHAR_LENGTH', [varchar], false, func_char_length, integer})!
	conn.register_func(Func{'COS', [double_precision], false, func_cos, double_precision})!
	conn.register_func(Func{'COSH', [double_precision], false, func_cosh, double_precision})!
	conn.register_func(Func{'EXP', [double_precision], false, func_exp, double_precision})!
	conn.register_func(Func{'FLOOR', [double_precision], false, func_floor, double_precision})!
	conn.register_func(Func{'FLOOR', [numeric], false, func_floor_numeric, numeric})!
	conn.register_func(Func{'LN', [double_precision], false, func_ln, double_precision})!
	conn.register_func(Func{'LOG10', [double_precision], false, func_log10, double_precision})!
	conn.register_func(Func{'LOWER', [varchar], false, func_lower, varchar})!
	conn.register_func(Func{'MOD', [double_precision, double_precision], false, func_mod, double_precision})!
	conn.register_func(Func{'MOD', [numeric, numeric], false, func_mod_numeric, numeric})!
	conn.register_func(Func{'OCTET_LENGTH', [Type{typ: .is_blob}], false, func_blob_octet_length, Type{typ: .is_bigint}})!
	conn.register_func(Func{'OCTET_LENGTH', [varchar], false, func_octet_length, integer})!
	conn.register_func(Func{'POSITION', [varchar, varchar], false, func_position, integer})!
	conn.register_func(Func{'POWER', [double_precision, double_precision], false, func_power, double_precision})!
	conn.register_func(Func{'SIN', [double_precision], false, func_sin, double_precision})!
	conn.register_func(Func{'SINH', [double_precision], false, func_sinh, double_precision})!
	conn.register_func(Func{'SQRT', [double_precision], false, func_sqrt, double_precision})!
	conn.register_func(Func{'TAN', [double_precision], false, func_tan, double_precision})!
	conn.register_func(Func{'TANH', [double_precision], false, func_tanh, double_precision})!
	conn.register_func(Func{'UPPER', [varchar], false, func_upper, varchar})!

	// Aggregate functions.
	conn.register_func(Func{'AVG', [double_precision], true, func_avg, double_precision})!
	conn.register_func(Func{'COUNT', [double_precision], true, func_count, integer})!
	conn.register_func(Func{'MAX', [double_precision], true, func_max, double_precision})!
	conn.register_func(Func{'MIN', [double_precision], true, func_min, double_precision})!
	conn.register_func(Func{'SUM', [double_precision], true, func_sum, double_precision})!
}
