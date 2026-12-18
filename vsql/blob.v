module vsql

import encoding.hex

// Canonical text interchange uses PostgreSQL bytea hex syntax.
pub fn new_blob_value(data []u8) Value {
	return Value{ typ: Type{ typ: .is_blob }, v: InternalValue{ string_value: r'\x' + data.hex() } }
}

pub fn parse_blob_value(input string) !Value {
	return blob_from_hex(if input.starts_with(r'\x') { input[2..] } else { input })
}

fn blob_from_hex(digits string) !Value {
	if digits.len % 2 != 0 || !digits.bytes().all(it.is_hex_digit()) {
		return error_with_code('invalid hexadecimal BLOB', sqlstate_to_int('22P02'))
	}
	return Value{ typ: Type{ typ: .is_blob }, v: InternalValue{ string_value: r'\x' + digits.to_lower_ascii() } }
}

pub fn (value Value) blob_bytes() ![]u8 {
	if value.is_null || value.typ.typ != .is_blob {
		return error('expected non-null BLOB')
	}
	if source := value.blob_source { return source.read(0, source.size) }
	text := value.string_value()
	if !text.starts_with(r'\x') {
		return error('invalid BLOB encoding')
	}
	return hex.decode(text[2..])
}

fn func_blob_octet_length(args []Value) !Value {
	if args[0].is_null {
		return new_null_value(.is_bigint)
	}
	return new_bigint_value(args[0].blob_size())
}

// A backend can supply immutable binary data without expanding it into SQL text.
pub struct BlobSource {
pub:
	ref      string
	checksum string
	size     i64
	read     fn (i64, i64) ![]u8 @[required]
}

pub fn deferred_blob(source BlobSource) Value {
	return Value{ typ: Type{ typ: .is_blob }, blob_source: source, v: InternalValue{ string_value: '' } }
}

pub fn (value Value) blob_size() i64 {
	if source := value.blob_source { return source.size }
	return (value.string_value().len - 2) / 2
}

pub fn (value Value) blob_range(start i64, end i64) ![]u8 {
	if source := value.blob_source { return source.read(start, end) }
	return hex.decode(value.string_value()[2 + int(start) * 2..2 + int(end) * 2])
}

fn compare_blob(x Value, y Value) !CompareResult {
	if a := x.blob_source {
		if b := y.blob_source {
			if a.checksum != '' && a.checksum == b.checksum && a.size == b.size { return .is_equal }
		}
	}
	xs, ys := x.blob_size(), y.blob_size()
	n := if xs < ys { xs } else { ys }
	for i := i64(0); i < n; i += 1048576 {
		end := if n - i > 1048576 { i + 1048576 } else { n }
		a, b := x.blob_range(i, end)!, y.blob_range(i, end)!
		for j, c in a {
			if c != b[j] { return if c < b[j] { .is_less } else { .is_greater } }
		}
	}
	return if xs < ys {
		.is_less
	} else if xs > ys {
		.is_greater
	} else {
		.is_equal
	}
}
