module vsql

fn coerce_pg_comparison_literal(compiled CompileResult, target Type, mut c Compiler) !CompileResult {
	source := compiled.pg_unknown_text or { return compiled }
	text := source.trim_space()
	invalid := error_with_code('invalid input syntax for type ${target.typ}: "${source}"',
		sqlstate_to_int('22P02'))
	value := if target.typ == .is_boolean {
		match text.to_lower_ascii() {
			't', 'tr', 'tru', 'true', 'y', 'ye', 'yes', 'on', '1' { new_boolean_value(true) }
			'f', 'fa', 'fal', 'fals', 'false', 'n', 'no', 'of', 'off', '0' { new_boolean_value(false) }
			else { return invalid }
		}
	} else {
		if target.uses_int() && target.pg_oid != 26 {
			digits := if text.starts_with('-') || text.starts_with('+') { text[1..] } else { text }
			if digits.len == 0 || !digits.bytes().all(it >= `0` && it <= `9`) {
				return invalid
			}
		}
		cast(mut c.conn, 'literal', new_varchar_value(source), target)!
	}
	return value.compile(mut c)
}
