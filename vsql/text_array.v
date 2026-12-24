module vsql

import strings

// parse_pg_text_array parses PostgreSQL text[] array literal syntax, e.g.
// '{a,b,"c,d","e\"f",NULL}'.
pub fn parse_pg_text_array(input string) ![]?string {
	s := input.trim_space()
	if s.len < 2 || s[0] != `{` || s[s.len - 1] != `}` {
		return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
	}
	inner := s[1..s.len - 1]
	if inner.trim_space() == '' {
		return []?string{}
	}
	mut result := []?string{}
	bytes := inner.bytes()
	mut i := 0
	for i < bytes.len {
		// Skip leading whitespace before element.
		for i < bytes.len && bytes[i] in [` `, `\t`, `\n`, `\r`] {
			i++
		}
		if i >= bytes.len {
			return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
		}
		if bytes[i] == `"` {
			i++
			mut buf := strings.new_builder(16)
			mut closed := false
			for i < bytes.len {
				ch := bytes[i]
				if ch == `\\` {
					i++
					if i >= bytes.len {
						return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
					}
					buf.write_u8(bytes[i])
					i++
					continue
				}
				if ch == `"` {
					i++
					closed = true
					break
				}
				buf.write_u8(ch)
				i++
			}
			if !closed {
				return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
			}
			result << ?string(buf.str())
			for i < bytes.len && bytes[i] in [` `, `\t`, `\n`, `\r`] {
				i++
			}
			if i < bytes.len {
				if bytes[i] != `,` {
					return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
				}
				i++
				if i >= bytes.len {
					return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
				}
			}
		} else {
			start := i
			mut buf := strings.new_builder(16)
			for i < bytes.len && bytes[i] != `,` {
				ch := bytes[i]
				if ch == `{` || ch == `}` || ch == `"` {
					return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
				}
				if ch == `\\` {
					i++
					if i >= bytes.len {
						return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
					}
					buf.write_u8(bytes[i])
					i++
					continue
				}
				buf.write_u8(ch)
				i++
			}
			raw := buf.str().trim_space()
			if raw.len == 0 && i == start {
				return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
			}
			if raw.to_upper_ascii() == 'NULL' && !inner[start..i].contains('\\') {
				result << ?string(none)
			} else {
				result << ?string(raw)
			}
			if i < bytes.len && bytes[i] == `,` {
				i++
				if i >= bytes.len {
					return error_with_code('malformed array literal: "${input}"', sqlstate_to_int('22P02'))
				}
			}
		}
	}
	return result
}

pub fn format_pg_text_array(elems []?string) string {
	if elems.len == 0 {
		return '{}'
	}
	mut buf := strings.new_builder(elems.len * 8 + 2)
	buf.write_u8(`{`)
	for idx, item in elems {
		if idx > 0 {
			buf.write_u8(`,`)
		}
		if val := item {
			if pg_text_array_needs_quoting(val) {
				buf.write_u8(`"`)
				for b in val.bytes() {
					if b == `"` || b == `\\` {
						buf.write_u8(`\\`)
					}
					buf.write_u8(b)
				}
				buf.write_u8(`"`)
			} else {
				buf.write_string(val)
			}
		} else {
			buf.write_string('NULL')
		}
	}
	buf.write_u8(`}`)
	return buf.str()
}

fn pg_text_array_needs_quoting(s string) bool {
	if s.len == 0 || s.to_upper_ascii() == 'NULL' {
		return true
	}
	for b in s.bytes() {
		if b in [`,`, `{`, `}`, `"`, `\\`, ` `, `\t`, `\n`, `\r`] {
			return true
		}
	}
	return false
}

pub fn new_text_array_value(raw string) !Value {
	elems := parse_pg_text_array(raw)!
	formatted := format_pg_text_array(elems)
	return Value{
		typ: Type{ typ: .is_text_array, pg_oid: 1009 }
		v:   InternalValue{ string_value: formatted }
	}
}

fn compare_text_array(xv Value, yv Value) !CompareResult {
	xs := parse_pg_text_array(xv.string_value())!
	ys := parse_pg_text_array(yv.string_value())!
	min_len := if xs.len < ys.len { xs.len } else { ys.len }
	for i in 0 .. min_len {
		xa := xs[i]
		ya := ys[i]
		if xa == none && ya == none {
			continue
		}
		if xa == none {
			return .is_greater
		}
		if ya == none {
			return .is_less
		}
		if xa < ya {
			return .is_less
		}
		if xa > ya {
			return .is_greater
		}
	}
	if xs.len < ys.len {
		return .is_less
	}
	if xs.len > ys.len {
		return .is_greater
	}
	return .is_equal
}
