module storage

import core

// A plain typed key encodes the indexed column after a presence byte.
// Expressions, composite keys and derived indexes cannot reconstruct it.
fn (index SchemaIndexDef) readable_key_column() string {
	if index.is_composite() || index.is_json_path() || index.is_field_selector()
		|| index.is_fts() || index.is_embedding() {
		return ''
	}
	return index.column
}

fn (index SchemaIndexDef) key_covers_columns(column ColumnDef, columns []string) bool {
	return columns.len == 1 && column.name == index.column
		&& core.query_key_covers_columns(index.readable_key_column(), column.typ.str(), columns)
}

// The index definition alone cannot tell whether a key without a payload
// has an unambiguous encoding. Resolve its type before costing the scan.
pub fn (index SchemaIndexDef) covers_projection(table TableDef, columns []string) bool {
	if index.can_cover_columns(columns) { return true }
	if index.is_composite() { return index.composite_projection(table, columns).fields.len > 0 }
	if columns.len != 1 || columns[0] != index.column { return false }
	column := table.column(index.column) or { return false }
	return index.key_covers_columns(column, columns)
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
	decode_index_column(mut data, column, encoded)!
	return data
}

fn decode_index_column(mut data TypedRowData, column ColumnDef, encoded []u8) ! {
	if encoded.len == 1 && encoded[0] == 0 && column.nullable {
		data.set_null(column.name)
	} else if encoded.len > 0 && encoded[0] == 1 {
		data.set(column.name, TypedValueEncoder.decode_value(encoded[1..], column.typ)!)
	} else {
		return error('invalid typed index key for ${column.name}')
	}
}
