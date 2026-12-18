module storage

const sql_composite_index_extension = 'sql_composite_indexes_v1'

fn validate_sql_composite_index(table TableDef, index SchemaIndexDef) ! {
	if index.key_columns.len < 2 || index.key_columns[0] != index.column
		|| index.is_json_path() || index.is_field_selector() || index.is_fts() || index.is_embedding() {
		return sql_constraint_error('42601', 'invalid composite index: ${index.name}')
	}
	mut seen := map[string]bool{}
	for name in index.key_columns {
		column := table.column(name)!
		if name in seen {
			return sql_constraint_error('42701', 'duplicate composite index column: ${name}')
		}
		if column.typ in [.markdown_, .json_, .blob_] {
			return sql_constraint_error('0A000', 'composite index requires scalar columns: ${name}')
		}
		seen[name] = true
	}
}

pub fn (index SchemaIndexDef) composite_index_value(table TableDef, row TypedRowData) !ColumnValue {
	mut tuple := []u8{}
	for name in index.key_columns {
		column := table.column(name)!
		value := row.get(name)!
		// Hex keeps the scalar ordering and leaves a distinct terminator for each field.
		tuple << TypedValueEncoder.encode_index_value(value, column)!.hex().bytes()
		tuple << u8(0)
	}
	return ColumnValue(tuple)
}
