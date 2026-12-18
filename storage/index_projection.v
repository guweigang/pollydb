module storage

// A plain typed key encodes the indexed column after a presence byte.
// Expressions, composite keys and derived indexes cannot reconstruct it.
fn (index SchemaIndexDef) readable_key_column() string {
	if index.is_composite() || index.is_json_path() || index.is_field_selector()
		|| index.is_fts() || index.is_embedding() {
		return ''
	}
	return index.column
}

fn (codec TypedRowCodec) decode_index_projection(index SchemaIndexDef, encoded []u8, payload []u8, columns []string) !TypedRowData {
	if !index.stores_projected_row() || index.column !in columns
		|| index.column in index.stored_columns || index.readable_key_column() == '' {
		return codec.decode_projected(payload, columns)
	}
	stored := columns.filter(it != index.column)
	mut data := if stored.len == 0 {
		TypedRowData.new()
	} else {
		codec.decode_projected(payload, stored)!
	}
	column := codec.table.column(index.column)!
	if encoded.len == 1 && encoded[0] == 0 && column.nullable {
		data.set_null(index.column)
	} else if encoded.len > 0 && encoded[0] == 1 {
		data.set(index.column, TypedValueEncoder.decode_value(encoded[1..], column.typ)!)
	} else {
		return error('invalid typed index key for ${index.name}')
	}
	return data
}
