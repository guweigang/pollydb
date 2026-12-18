module storage

// Version the physical namespace, leaving the logical scalar and composite
// encodings intact. Zero sorts below every nonzero byte, and 00 00 sorts
// below an escaped zero (00 ff), even for an empty value or a proper prefix.
const index_view_scope = 'i2|'
const legacy_index_scope = 'i|'

fn append_index_component(mut out []u8, key []u8) {
	mut start := 0
	for i, b in key {
		if b == 0 {
			out << key[start..i + 1]
			out << u8(255)
			start = i + 1
		}
	}
	out << key[start..]
}

// A partial component has no terminator. Used for prefix and tuple bounds.
fn index_component_prefix(prefix []u8, key []u8) []u8 {
	mut out := []u8{cap: prefix.len + key.len}
	out << prefix
	append_index_component(mut out, key)
	return out
}

fn build_index_entry_key(prefix []u8, index_key []u8, primary_key []u8) []u8 {
	mut out := []u8{cap: prefix.len + index_key.len + 2 + primary_key.len}
	out << prefix
	append_index_component(mut out, index_key)
	out << u8(0)
	out << u8(0)
	out << primary_key
	return out
}

// The primary key occupies the entire remaining suffix, including zeros.
// Return a borrowed component when no unescaping is needed.
fn split_index_suffix(suffix []u8) !([]u8, []u8) {
	mut start := 0
	mut i := 0
	mut decoded := []u8{}
	for i + 1 < suffix.len {
		if suffix[i] != 0 {
			i++
			continue
		}
		if suffix[i + 1] == 0 {
			if start == 0 {
				return suffix[..i], suffix[i + 2..]
			}
			decoded << suffix[start..i]
			return decoded, suffix[i + 2..]
		}
		if suffix[i + 1] != 255 {
			return error('invalid index component escape')
		}
		decoded << suffix[start..i + 1]
		i += 2
		start = i
	}
	return error('unterminated index component')
}
