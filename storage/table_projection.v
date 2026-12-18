module storage

// Resolve names once per cursor. Native rows have a stable column order.
// SQL layout rows may contain dropped slots or need historical defaults.
struct TableProjection {
	fields []bool
	layout map[string]ColumnDef
}

fn (codec TypedRowCodec) table_projection(names []string) !TableProjection {
	if names.len == 0 { return TableProjection{} }
	selected := codec.sql_layout_selection(names)!
	if codec.table.sql_layout.slots.len > 0 {
		return TableProjection{ layout: selected }
	}
	return TableProjection{ fields: codec.table.columns.map(it.name in selected) }
}

fn (projection TableProjection) decode(codec TypedRowCodec, data []u8) !TypedRowData {
	if projection.fields.len > 0 {
		return codec.decode_table_fields(data, projection.fields)
	}
	if projection.layout.len > 0 {
		return codec.decode_selected_layout(data, projection.layout)
	}
	return codec.decode(data)
}

// project selects columns for subsequent reads. Empty restores full rows.
pub fn (mut cursor BranchRowScanCursor) project(names []string) ! {
	cursor.projection = cursor.codec.table_projection(names)!
}

pub fn (mut cursor TypedTableCursor) project(names []string) ! {
	cursor.projection = cursor.view.schema.codec.table_projection(names)!
}
