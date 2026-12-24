module vsql

import strconv
import strings

pub enum JsonbKind {
	null_val
	bool_val
	num_val
	str_val
	arr_val
	obj_val
}

pub struct JsonbMember {
pub:
	key string
	val JsonbNode
}

pub struct JsonbNode {
pub:
	kind     JsonbKind
	bool_val bool
	num_val  string
	str_val  string
	arr_val  []JsonbNode
	obj_val  []JsonbMember
}

struct JsonbParser {
	src []u8
mut:
	pos int
}

fn jsonb_invalid(msg string) IError {
	return error_with_code('invalid input syntax for type jsonb: ${msg}', sqlstate_to_int('22P02'))
}

pub fn parse_jsonb(input string) !JsonbNode {
	mut p := JsonbParser{ src: input.bytes(), pos: 0 }
	p.skip_ws()
	if p.pos >= p.src.len {
		return jsonb_invalid('empty input')
	}
	node := p.parse_value(0)!
	p.skip_ws()
	if p.pos != p.src.len {
		return jsonb_invalid('unexpected trailing token')
	}
	return node
}

fn (mut p JsonbParser) skip_ws() {
	for p.pos < p.src.len && p.src[p.pos] in [` `, `\t`, `\n`, `\r`] {
		p.pos++
	}
}

fn (mut p JsonbParser) parse_value(depth int) !JsonbNode {
	if depth > 256 {
		return jsonb_invalid('maximum nesting depth exceeded')
	}
	p.skip_ws()
	if p.pos >= p.src.len {
		return jsonb_invalid('unexpected end of input')
	}
	ch := p.src[p.pos]
	return match ch {
		`{` { p.parse_object(depth + 1) }
		`[` { p.parse_array(depth + 1) }
		`"` { JsonbNode{ kind: .str_val, str_val: p.parse_string()! } }
		`t` { p.parse_true() }
		`f` { p.parse_false() }
		`n` { p.parse_null() }
		`-`, `0`...`9` { p.parse_number() }
		else { jsonb_invalid('unexpected character "${rune(ch)}"') }
	}
}

fn (mut p JsonbParser) parse_true() !JsonbNode {
	if p.pos + 4 <= p.src.len && p.src[p.pos..p.pos + 4].bytestr() == 'true' {
		p.pos += 4
		return JsonbNode{ kind: .bool_val, bool_val: true }
	}
	return jsonb_invalid('expected true')
}

fn (mut p JsonbParser) parse_false() !JsonbNode {
	if p.pos + 5 <= p.src.len && p.src[p.pos..p.pos + 5].bytestr() == 'false' {
		p.pos += 5
		return JsonbNode{ kind: .bool_val, bool_val: false }
	}
	return jsonb_invalid('expected false')
}

fn (mut p JsonbParser) parse_null() !JsonbNode {
	if p.pos + 4 <= p.src.len && p.src[p.pos..p.pos + 4].bytestr() == 'null' {
		p.pos += 4
		return JsonbNode{ kind: .null_val }
	}
	return jsonb_invalid('expected null')
}

fn (mut p JsonbParser) parse_number() !JsonbNode {
	start := p.pos
	if p.src[p.pos] == `-` {
		p.pos++
		if p.pos >= p.src.len {
			return jsonb_invalid('invalid number')
		}
	}
	if p.src[p.pos] == `0` {
		p.pos++
		if p.pos < p.src.len && p.src[p.pos] >= `0` && p.src[p.pos] <= `9` {
			return jsonb_invalid('leading zeros are not allowed in JSON numbers')
		}
	} else if p.src[p.pos] >= `1` && p.src[p.pos] <= `9` {
		for p.pos < p.src.len && p.src[p.pos] >= `0` && p.src[p.pos] <= `9` {
			p.pos++
		}
	} else {
		return jsonb_invalid('invalid number')
	}
	if p.pos < p.src.len && p.src[p.pos] == `.` {
		p.pos++
		if p.pos >= p.src.len || p.src[p.pos] < `0` || p.src[p.pos] > `9` {
			return jsonb_invalid('invalid fractional number')
		}
		for p.pos < p.src.len && p.src[p.pos] >= `0` && p.src[p.pos] <= `9` {
			p.pos++
		}
	}
	if p.pos < p.src.len && p.src[p.pos] in [`e`, `E`] {
		p.pos++
		if p.pos < p.src.len && p.src[p.pos] in [`+`, `-`] {
			p.pos++
		}
		if p.pos >= p.src.len || p.src[p.pos] < `0` || p.src[p.pos] > `9` {
			return jsonb_invalid('invalid exponent')
		}
		for p.pos < p.src.len && p.src[p.pos] >= `0` && p.src[p.pos] <= `9` {
			p.pos++
		}
	}
	raw := p.src[start..p.pos].bytestr()
	return JsonbNode{ kind: .num_val, num_val: normalize_jsonb_number(raw) }
}

fn normalize_jsonb_number(raw string) string {
	// Keep plain integer/decimal representations as PostgreSQL numeric does; expand scientific notation cleanly.
	if raw == '-0' {
		return '0'
	}
	if !raw.contains('e') && !raw.contains('E') {
		return raw
	}
	// Parse mantissa and exponent to exact decimal string.
	mut idx := raw.index('e') or { raw.index('E') or { -1 } }
	if idx < 0 {
		return raw
	}
	mantissa := raw[..idx]
	exp := strconv.parse_int(raw[idx + 1..], 10, 32) or { return raw }
	mut neg := false
	mut body := mantissa
	if body.starts_with('-') {
		neg = true
		body = body[1..]
	}
	dot := body.index('.') or { -1 }
	mut digits := ''
	mut frac_len := 0
	if dot >= 0 {
		digits = body[..dot] + body[dot + 1..]
		frac_len = body.len - dot - 1
	} else {
		digits = body
	}
	digits = digits.trim_left('0')
	if digits == '' {
		return '0'
	}
	shift := int(exp) - frac_len
	if shift > 1000 || shift < -1000 {
		return raw
	}
	prefix := if neg { '-' } else { '' }
	if shift >= 0 {
		return prefix + digits + strings.repeat(`0`, shift)
	}
	point := digits.len + shift
	if point > 0 {
		return prefix + digits[..point] + '.' + digits[point..]
	}
	return prefix + '0.' + strings.repeat(`0`, -point) + digits
}

fn (mut p JsonbParser) parse_string() !string {
	if p.pos >= p.src.len || p.src[p.pos] != `"` {
		return jsonb_invalid('expected string')
	}
	p.pos++
	mut buf := strings.new_builder(32)
	for p.pos < p.src.len {
		ch := p.src[p.pos]
		p.pos++
		if ch == `"` {
			return buf.str()
		}
		if ch < 0x20 {
			return jsonb_invalid('unescaped control character in string')
		}
		if ch != `\\` {
			buf.write_u8(ch)
			continue
		}
		if p.pos >= p.src.len {
			return jsonb_invalid('unterminated string escape')
		}
		esc := p.src[p.pos]
		p.pos++
		match esc {
			`"` { buf.write_u8(`"`) }
			`\\` { buf.write_u8(`\\`) }
			`/` { buf.write_u8(`/`) }
			`b` { buf.write_u8(0x08) }
			`f` { buf.write_u8(0x0c) }
			`n` { buf.write_u8(`\n`) }
			`r` { buf.write_u8(`\r`) }
			`t` { buf.write_u8(`\t`) }
			`u` {
				code := p.parse_hex4()!
				if code == 0 {
					return jsonb_invalid(r'\u0000 cannot be converted to jsonb')
				}
				if code >= 0xd800 && code <= 0xdbff {
					if p.pos + 6 > p.src.len || p.src[p.pos] != `\\` || p.src[p.pos + 1] != `u` {
						return jsonb_invalid('invalid unicode surrogate pair')
					}
					p.pos += 2
					low := p.parse_hex4()!
					if low < 0xdc00 || low > 0xdfff {
						return jsonb_invalid('invalid unicode surrogate pair')
					}
					cp := rune(0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00))
					buf.write_rune(cp)
				} else if code >= 0xdc00 && code <= 0xdfff {
					return jsonb_invalid('unexpected low surrogate')
				} else {
					buf.write_rune(rune(code))
				}
			}
			else {
				return jsonb_invalid('invalid escape sequence')
			}
		}
	}
	return jsonb_invalid('unterminated string')
}

fn (mut p JsonbParser) parse_hex4() !u32 {
	if p.pos + 4 > p.src.len {
		return jsonb_invalid('incomplete unicode escape')
	}
	mut val := u32(0)
	for _ in 0 .. 4 {
		c := p.src[p.pos]
		p.pos++
		digit := if c >= `0` && c <= `9` {
			u32(c - `0`)
		} else if c >= `a` && c <= `f` {
			u32(c - `a` + 10)
		} else if c >= `A` && c <= `F` {
			u32(c - `A` + 10)
		} else {
			return jsonb_invalid('invalid hex digit in unicode escape')
		}
		val = (val << 4) | digit
	}
	return val
}

fn (mut p JsonbParser) parse_array(depth int) !JsonbNode {
	p.pos++ // skip '['
	p.skip_ws()
	mut items := []JsonbNode{}
	if p.pos < p.src.len && p.src[p.pos] == `]` {
		p.pos++
		return JsonbNode{ kind: .arr_val, arr_val: items }
	}
	for {
		items << p.parse_value(depth)!
		p.skip_ws()
		if p.pos >= p.src.len {
			return jsonb_invalid('unterminated array')
		}
		if p.src[p.pos] == `]` {
			p.pos++
			return JsonbNode{ kind: .arr_val, arr_val: items }
		}
		if p.src[p.pos] != `,` {
			return jsonb_invalid('expected "," or "]" in array')
		}
		p.pos++
	}
	return jsonb_invalid('unterminated array')
}

fn (mut p JsonbParser) parse_object(depth int) !JsonbNode {
	p.pos++ // skip '{'
	p.skip_ws()
	mut members := map[string]JsonbNode{}
	if p.pos < p.src.len && p.src[p.pos] == `}` {
		p.pos++
		return JsonbNode{ kind: .obj_val }
	}
	for {
		p.skip_ws()
		key := p.parse_string()!
		p.skip_ws()
		if p.pos >= p.src.len || p.src[p.pos] != `:` {
			return jsonb_invalid('expected ":" after object key')
		}
		p.pos++
		val := p.parse_value(depth)!
		// PostgreSQL jsonb keeps the last value for duplicate keys.
		members[key] = val
		p.skip_ws()
		if p.pos >= p.src.len {
			return jsonb_invalid('unterminated object')
		}
		if p.src[p.pos] == `}` {
			p.pos++
			return jsonb_object_from_map(members)
		}
		if p.src[p.pos] != `,` {
			return jsonb_invalid('expected "," or "}" in object')
		}
		p.pos++
	}
	return jsonb_invalid('unterminated object')
}

fn jsonb_key_less(a string, b string) bool {
	if a.len != b.len {
		return a.len < b.len
	}
	return a < b
}

fn jsonb_object_from_map(members map[string]JsonbNode) JsonbNode {
	mut keys := members.keys()
	keys.sort_with_compare(fn (a &string, b &string) int {
		if a.len != b.len {
			return if a.len < b.len { -1 } else { 1 }
		}
		if *a < *b {
			return -1
		}
		if *a > *b {
			return 1
		}
		return 0
	})
	mut sorted := []JsonbMember{cap: keys.len}
	for k in keys {
		sorted << JsonbMember{ key: k, val: members[k] }
	}
	return JsonbNode{ kind: .obj_val, obj_val: sorted }
}

pub fn (n JsonbNode) encode() string {
	mut buf := strings.new_builder(32)
	n.write_to(mut buf)
	return buf.str()
}

fn (n JsonbNode) write_to(mut buf strings.Builder) {
	match n.kind {
		.null_val {
			buf.write_string('null')
		}
		.bool_val {
			buf.write_string(if n.bool_val { 'true' } else { 'false' })
		}
		.num_val {
			buf.write_string(n.num_val)
		}
		.str_val {
			write_jsonb_string(mut buf, n.str_val)
		}
		.arr_val {
			buf.write_u8(`[`)
			for i, item in n.arr_val {
				if i > 0 {
					buf.write_string(', ')
				}
				item.write_to(mut buf)
			}
			buf.write_u8(`]`)
		}
		.obj_val {
			buf.write_u8(`{`)
			for i, member in n.obj_val {
				if i > 0 {
					buf.write_string(', ')
				}
				write_jsonb_string(mut buf, member.key)
				buf.write_string(': ')
				member.val.write_to(mut buf)
			}
			buf.write_u8(`}`)
		}
	}
}

fn write_jsonb_string(mut buf strings.Builder, s string) {
	buf.write_u8(`"`)
	for b in s.bytes() {
		match b {
			`"` { buf.write_string(r'\"') }
			`\\` { buf.write_string(r'\\') }
			0x08 { buf.write_string(r'\b') }
			0x0c { buf.write_string(r'\f') }
			`\n` { buf.write_string(r'\n') }
			`\r` { buf.write_string(r'\r') }
			`\t` { buf.write_string(r'\t') }
			else {
				if b < 0x20 {
					buf.write_string('\\u00${b:02x}')
				} else {
					buf.write_u8(b)
				}
			}
		}
	}
	buf.write_u8(`"`)
}

pub fn new_jsonb_value(raw string) !Value {
	node := parse_jsonb(raw)!
	return Value{
		typ: Type{ typ: .is_jsonb, pg_oid: 3802 }
		v:   InternalValue{ string_value: node.encode() }
	}
}

fn new_jsonb_value_from_node(node JsonbNode) Value {
	return Value{
		typ: Type{ typ: .is_jsonb, pg_oid: 3802 }
		v:   InternalValue{ string_value: node.encode() }
	}
}

fn (n JsonbNode) type_rank() int {
	// PostgreSQL jsonb ordering: null < string < number < boolean < array < object
	return match n.kind {
		.null_val { 0 }
		.str_val { 1 }
		.num_val { 2 }
		.bool_val { 3 }
		.arr_val { 4 }
		.obj_val { 5 }
	}
}

fn compare_jsonb_nodes(a JsonbNode, b JsonbNode) !CompareResult {
	ra := a.type_rank()
	rb := b.type_rank()
	if ra != rb {
		return if ra < rb { .is_less } else { .is_greater }
	}
	match a.kind {
		.null_val {
			return .is_equal
		}
		.bool_val {
			if a.bool_val == b.bool_val {
				return .is_equal
			}
			return if !a.bool_val && b.bool_val { .is_less } else { .is_greater }
		}
		.str_val {
			if a.str_val < b.str_val {
				return .is_less
			}
			if a.str_val > b.str_val {
				return .is_greater
			}
			return .is_equal
		}
		.num_val {
			na := new_numeric_from_string(a.num_val)
			nb := new_numeric_from_string(b.num_val)
			return na.compare(nb)
		}
		.arr_val {
			if a.arr_val.len != b.arr_val.len {
				return if a.arr_val.len < b.arr_val.len { .is_less } else { .is_greater }
			}
			for i in 0 .. a.arr_val.len {
				cmp := compare_jsonb_nodes(a.arr_val[i], b.arr_val[i])!
				if cmp != .is_equal {
					return cmp
				}
			}
			return .is_equal
		}
		.obj_val {
			if a.obj_val.len != b.obj_val.len {
				return if a.obj_val.len < b.obj_val.len { .is_less } else { .is_greater }
			}
			for i in 0 .. a.obj_val.len {
				ma := a.obj_val[i]
				mb := b.obj_val[i]
				if ma.key != mb.key {
					return if jsonb_key_less(ma.key, mb.key) { .is_less } else { .is_greater }
				}
				cmp := compare_jsonb_nodes(ma.val, mb.val)!
				if cmp != .is_equal {
					return cmp
				}
			}
			return .is_equal
		}
	}
}

fn compare_jsonb(xv Value, yv Value) !CompareResult {
	a := parse_jsonb(xv.string_value())!
	b := parse_jsonb(yv.string_value())!
	return compare_jsonb_nodes(a, b)
}

fn (n JsonbNode) get_key(key string) ?JsonbNode {
	if n.kind != .obj_val {
		return none
	}
	for member in n.obj_val {
		if member.key == key {
			return member.val
		}
	}
	return none
}

fn (n JsonbNode) get_index(idx i64) ?JsonbNode {
	if n.kind != .arr_val {
		return none
	}
	actual := if idx < 0 { i64(n.arr_val.len) + idx } else { idx }
	if actual < 0 || actual >= i64(n.arr_val.len) {
		return none
	}
	return n.arr_val[int(actual)]
}

fn (n JsonbNode) extract_path(path []?string) ?JsonbNode {
	mut current := n
	for segment in path {
		key := segment or { return none }
		if current.kind == .obj_val {
			current = current.get_key(key) or { return none }
		} else if current.kind == .arr_val {
			idx := strconv.parse_int(key, 10, 64) or { return none }
			current = current.get_index(idx) or { return none }
		} else {
			return none
		}
	}
	return current
}

fn (n JsonbNode) delete_path(path []?string) JsonbNode {
	if path.len == 0 {
		return n
	}
	key := path[0] or { return n }
	if path.len == 1 {
		if n.kind == .obj_val {
			mut members := []JsonbMember{cap: n.obj_val.len}
			for member in n.obj_val {
				if member.key != key {
					members << member
				}
			}
			return JsonbNode{ kind: .obj_val, obj_val: members }
		}
		if n.kind == .arr_val {
			idx := strconv.parse_int(key, 10, 64) or { return n }
			actual := if idx < 0 { i64(n.arr_val.len) + idx } else { idx }
			if actual < 0 || actual >= i64(n.arr_val.len) {
				return n
			}
			mut items := []JsonbNode{cap: n.arr_val.len - 1}
			for i, item in n.arr_val {
				if i64(i) != actual {
					items << item
				}
			}
			return JsonbNode{ kind: .arr_val, arr_val: items }
		}
		return n
	}
	rest := path[1..]
	if n.kind == .obj_val {
		mut members := []JsonbMember{cap: n.obj_val.len}
		for member in n.obj_val {
			if member.key == key {
				members << JsonbMember{ key: member.key, val: member.val.delete_path(rest) }
			} else {
				members << member
			}
		}
		return JsonbNode{ kind: .obj_val, obj_val: members }
	}
	if n.kind == .arr_val {
		idx := strconv.parse_int(key, 10, 64) or { return n }
		actual := if idx < 0 { i64(n.arr_val.len) + idx } else { idx }
		if actual < 0 || actual >= i64(n.arr_val.len) {
			return n
		}
		mut items := n.arr_val.clone()
		items[int(actual)] = items[int(actual)].delete_path(rest)
		return JsonbNode{ kind: .arr_val, arr_val: items }
	}
	return n
}

fn (n JsonbNode) set_path(path []?string, new_val JsonbNode, create_missing bool) JsonbNode {
	if path.len == 0 {
		return n
	}
	key := path[0] or { return n }
	if path.len == 1 {
		if n.kind == .obj_val {
			mut members := map[string]JsonbNode{}
			mut exists := false
			for member in n.obj_val {
				if member.key == key {
					exists = true
				}
				members[member.key] = member.val
			}
			if !exists && !create_missing {
				return n
			}
			members[key] = new_val
			return jsonb_object_from_map(members)
		}
		if n.kind == .arr_val {
			idx := strconv.parse_int(key, 10, 64) or { return n }
			actual := if idx < 0 { i64(n.arr_val.len) + idx } else { idx }
			if actual >= 0 && actual < i64(n.arr_val.len) {
				mut items := n.arr_val.clone()
				items[int(actual)] = new_val
				return JsonbNode{ kind: .arr_val, arr_val: items }
			}
			if !create_missing {
				return n
			}
			if actual >= i64(n.arr_val.len) {
				mut items := n.arr_val.clone()
				items << new_val
				return JsonbNode{ kind: .arr_val, arr_val: items }
			}
			// Negative out-of-bounds prepends.
			mut items := []JsonbNode{cap: n.arr_val.len + 1}
			items << new_val
			items << n.arr_val
			return JsonbNode{ kind: .arr_val, arr_val: items }
		}
		return n
	}
	rest := path[1..]
	if n.kind == .obj_val {
		mut members := []JsonbMember{cap: n.obj_val.len}
		for member in n.obj_val {
			if member.key == key {
				members << JsonbMember{ key: member.key, val: member.val.set_path(rest, new_val, create_missing) }
			} else {
				members << member
			}
		}
		return JsonbNode{ kind: .obj_val, obj_val: members }
	}
	if n.kind == .arr_val {
		idx := strconv.parse_int(key, 10, 64) or { return n }
		actual := if idx < 0 { i64(n.arr_val.len) + idx } else { idx }
		if actual < 0 || actual >= i64(n.arr_val.len) {
			return n
		}
		mut items := n.arr_val.clone()
		items[int(actual)] = items[int(actual)].set_path(rest, new_val, create_missing)
		return JsonbNode{ kind: .arr_val, arr_val: items }
	}
	return n
}

fn (n JsonbNode) as_text_value() Value {
	return match n.kind {
		.null_val { Value{ typ: pg_text_type, is_null: true } }
		.str_val { Value{ ...new_varchar_value(n.str_val), typ: pg_text_type } }
		else { Value{ ...new_varchar_value(n.encode()), typ: pg_text_type } }
	}
}

fn (n JsonbNode) typeof_name() string {
	return match n.kind {
		.null_val { 'null' }
		.bool_val { 'boolean' }
		.num_val { 'number' }
		.str_val { 'string' }
		.arr_val { 'array' }
		.obj_val { 'object' }
	}
}

fn eval_jsonb_key_exists(left Value, right Value) !Value {
	if left.is_null || right.is_null {
		return new_unknown_value()
	}
	if left.typ.typ != .is_jsonb {
		return sqlstate_42883('operator does not exist: ${left.typ} ? ${right.typ}')
	}
	if !right.typ.uses_string() {
		return sqlstate_42883('operator does not exist: ${left.typ} ? ${right.typ}')
	}
	node := parse_jsonb(left.string_value())!
	key := right.string_value()
	matched := match node.kind {
		.obj_val { node.get_key(key) != none }
		.arr_val { node.arr_val.any(it.kind == .str_val && it.str_val == key) }
		.str_val { node.str_val == key }
		else { false }
	}
	return new_boolean_value(matched)
}

struct JsonbOperatorExpr {
	left  &ValueExpressionPrimary
	op    string // '->', '->>', '#>', '#-'
	right &ValueExpressionPrimary
	neg_index bool
}

fn new_jsonb_op_expr(left ValueExpressionPrimary, op string, right ValueExpressionPrimary, neg_index bool) ValueExpressionPrimary {
	return ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(JsonbOperatorExpr{
		left:      ast_ref(left)
		op:        op
		right:     ast_ref(right)
		neg_index: neg_index
	}))
}

fn (e JsonbOperatorExpr) pstr(params map[string]Value) string {
	neg := if e.neg_index { '-' } else { '' }
	return '${e.left.pstr(params)} ${e.op} ${neg}${e.right.pstr(params)}'
}

fn (e JsonbOperatorExpr) compile(mut c Compiler) !CompileResult {
	compiled_left := e.left.compile(mut c)!
	compiled_right := e.right.compile(mut c)!
	c.conn.hint_pg_parameter_type(compiled_left.parameter_name, Type{ typ: .is_jsonb, pg_oid: 3802 })!
	if e.op in ['#>', '#-'] {
		c.conn.hint_pg_parameter_type(compiled_right.parameter_name, Type{ typ: .is_text_array, pg_oid: 1009 })!
	} else if e.neg_index {
		c.conn.hint_pg_parameter(compiled_right.parameter_name, .is_integer)!
	} else {
		c.conn.hint_pg_parameter_type(compiled_right.parameter_name, pg_text_type)!
	}
	result_type := if e.op == '->>' {
		pg_text_type
	} else {
		Type{ typ: .is_jsonb, pg_oid: 3802 }
	}
	op := e.op
	neg_index := e.neg_index
	return CompileResult{
		typ:          result_type
		contains_agg: compiled_left.contains_agg || compiled_right.contains_agg
		run:          fn [compiled_left, compiled_right, op, neg_index, result_type] (mut conn Connection, data Row, params map[string]Value) !Value {
			left := compiled_left.run(mut conn, data, params)!
			right := compiled_right.run(mut conn, data, params)!
			if left.is_null || right.is_null {
				return Value{ typ: result_type, is_null: true }
			}
			left_json := if left.typ.typ == .is_jsonb {
				left
			} else {
				return sqlstate_42883('operator does not exist: ${left.typ} ${op} ${right.typ}')
			}
			node := parse_jsonb(left_json.string_value())!
			match op {
				'->', '->>' {
					extracted := if neg_index || right.typ.typ in [.is_smallint, .is_integer, .is_bigint] {
						idx := if neg_index { -right.as_int() } else { right.int_value() }
						node.get_index(idx)
					} else if right.typ.uses_string() {
						node.get_key(right.string_value())
					} else {
						return sqlstate_42883('operator does not exist: ${left.typ} ${op} ${right.typ}')
					}
					if found := extracted {
						return if op == '->>' {
							found.as_text_value()
						} else {
							new_jsonb_value_from_node(found)
						}
					}
					return Value{ typ: result_type, is_null: true }
				}
				'#>' {
					path_raw := if right.typ.typ == .is_text_array || right.typ.uses_string() {
						right.string_value()
					} else {
						return sqlstate_42883('operator does not exist: ${left.typ} #> ${right.typ}')
					}
					path := parse_pg_text_array(path_raw)!
					if found := node.extract_path(path) {
						return new_jsonb_value_from_node(found)
					}
					return Value{ typ: result_type, is_null: true }
				}
				'#-' {
					path_raw := if right.typ.typ == .is_text_array || right.typ.uses_string() {
						right.string_value()
					} else {
						return sqlstate_42883('operator does not exist: ${left.typ} #- ${right.typ}')
					}
					path := parse_pg_text_array(path_raw)!
					return new_jsonb_value_from_node(node.delete_path(path))
				}
				else {
					return sqlstate_42883('unknown jsonb operator ${op}')
				}
			}
		}
	}
}

fn func_jsonb_typeof(args []Value) !Value {
	if args[0].is_null {
		return Value{ typ: pg_text_type, is_null: true }
	}
	node := parse_jsonb(args[0].string_value())!
	return Value{ ...new_varchar_value(node.typeof_name()), typ: pg_text_type }
}

fn func_jsonb_set_3(args []Value) !Value {
	return eval_jsonb_set(args[0], args[1], args[2], new_boolean_value(true))
}

fn func_jsonb_set_4(args []Value) !Value {
	return eval_jsonb_set(args[0], args[1], args[2], args[3])
}

fn eval_jsonb_set(target Value, path_val Value, new_val Value, create_missing_val Value) !Value {
	if target.is_null || path_val.is_null || new_val.is_null || create_missing_val.is_null {
		return Value{ typ: Type{ typ: .is_jsonb, pg_oid: 3802 }, is_null: true }
	}
	node := parse_jsonb(target.string_value())!
	path := parse_pg_text_array(path_val.string_value())!
	replacement := parse_jsonb(new_val.string_value())!
	create_missing := create_missing_val.bool_value() == .is_true
	return new_jsonb_value_from_node(node.set_path(path, replacement, create_missing))
}

fn func_to_jsonb(args []Value) !Value {
	v := args[0]
	if v.is_null {
		return Value{ typ: Type{ typ: .is_jsonb, pg_oid: 3802 }, is_null: true }
	}
	node := match v.typ.typ {
		.is_jsonb {
			parse_jsonb(v.string_value())!
		}
		.is_boolean {
			JsonbNode{ kind: .bool_val, bool_val: v.bool_value() == .is_true }
		}
		.is_smallint, .is_integer, .is_bigint {
			JsonbNode{ kind: .num_val, num_val: v.int_value().str() }
		}
		.is_real, .is_double_precision {
			num := v.f64_value()
			JsonbNode{ kind: .num_val, num_val: strconv.f64_to_str_l(num) }
		}
		.is_numeric, .is_decimal {
			JsonbNode{ kind: .num_val, num_val: v.str() }
		}
		.is_varchar, .is_character {
			JsonbNode{ kind: .str_val, str_val: v.string_value() }
		}
		.is_text_array {
			elems := parse_pg_text_array(v.string_value())!
			mut items := []JsonbNode{cap: elems.len}
			for item in elems {
				if s := item {
					items << JsonbNode{ kind: .str_val, str_val: s }
				} else {
					items << JsonbNode{ kind: .null_val }
				}
			}
			JsonbNode{ kind: .arr_val, arr_val: items }
		}
		.is_date, .is_time_without_time_zone, .is_time_with_time_zone,
		.is_timestamp_without_time_zone, .is_timestamp_with_time_zone {
			JsonbNode{ kind: .str_val, str_val: v.temporal_text()! }
		}
		.is_blob {
			JsonbNode{ kind: .str_val, str_val: v.string_value() }
		}
	}
	return new_jsonb_value_from_node(node)
}
