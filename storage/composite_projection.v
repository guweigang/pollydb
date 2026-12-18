module storage

import encoding.hex

// One slot per tuple component. A blank slot skips an unrequested field.
// Keep the payload projection separate so a key-only read needs no value.
struct CompositeProjection {
	fields []ColumnDef
	stored []string
}

fn (index SchemaIndexDef) composite_projection(table TableDef, columns []string) CompositeProjection {
	if !index.is_composite() || columns.len == 0 || index.can_cover_columns(columns) {
		return CompositeProjection{}
	}
	mut stored := []string{}
	for name in columns {
		if name in index.key_columns { continue }
		if !index.stores_projected_row() || name !in index.stored_columns {
			return CompositeProjection{}
		}
		stored << name
	}
	mut fields := []ColumnDef{len: index.key_columns.len}
	for i, name in index.key_columns {
		if name in columns {
			fields[i] = table.column(name) or { return CompositeProjection{} }
		}
	}
	return CompositeProjection{fields, stored}
}

fn (projection CompositeProjection) available(value []u8) bool {
	return projection.fields.len > 0 && (projection.stored.len == 0 || value.len > 0)
}

fn (projection CompositeProjection) decode(codec TypedRowCodec, key []u8, value []u8) !TypedRowData {
	if key.len == 0 || key[0] != 1 { return error('invalid composite index key') }
	mut data := if projection.stored.len == 0 {
		TypedRowData.new()
	} else {
		codec.decode_projected(value, projection.stored)!
	}
	mut start := 1
	for field in projection.fields {
		size := bytes_index_byte(key[start..], 0) or { return error('unterminated composite index field') }
		// The first encoded byte is always a presence tag. Reject odd
		// lengths and prefixes that a permissive hex decoder would accept.
		if size < 2 || size % 2 != 0 || key[start] != `0` || key[start + 1] !in [`0`, `1`] {
			return error('invalid composite index field')
		}
		if field.name != '' {
			encoded := hex.decode(key[start..start + size].bytestr())!
			decode_index_column(mut data, field, encoded)!
		}
		start += size + 1
	}
	if start != key.len { return error('trailing composite index data') }
	return data
}
