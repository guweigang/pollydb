module storage

import encoding.hex
import strconv

// Version two tokens carry logical values, independent of physical key
// framing. JSON must never interpret arbitrary key bytes as UTF-8.
pub fn encode_index_anchor(value ColumnValue) string {
	return match value {
		string { 's' + value.bytes().hex() }
		[]u8 { 'b' + value.hex() }
		bool {
			if value { 't' } else { 'f' }
		}
		i64 { 'i' + value.str() }
		f64 { 'd' + value.strsci(16) }
		NullValue { 'n' }
		MarkdownRef, BlobRef { '' }
	}
}

pub fn decode_index_anchor(encoded string) !ColumnValue {
	if encoded.len == 0 { return error('empty index anchor') }
	raw := encoded[1..]
	match encoded[0] {
		`s` { return ColumnValue(hex.decode(raw)!.bytestr()) }
		`b` { return ColumnValue(hex.decode(raw)!) }
		`i` { return ColumnValue(strconv.parse_int(raw, 10, 64)!) }
		`d` { return ColumnValue(strconv.atof64(raw)!) }
		`t`, `f`, `n` {
			if raw.len != 0 { return error('invalid index anchor') }
			if encoded == 'n' { return NullValue{} }
			return ColumnValue(encoded == 't')
		}
		else { return error('unknown index anchor type') }
	}
}
