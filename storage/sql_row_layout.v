module storage

const sql_layout_extension = 'sql_table_layouts_v1'

// Physical slots keep their original order across SQL schema changes. An
// empty slot is a dropped column. Newly added columns occupy fresh slots.
struct SQLRowLayout {
	minimum int
	slots   []string
	missing map[string][]u8
	casts   map[string]SQLHistoricalCast
}

struct SQLTableLayout {
	row     SQLRowLayout
	aliases []string
	primary_constraint string
}

pub fn (table TableDef) sql_column_aliases() []string {
	return table.sql_column_aliases.clone()
}

fn (table TableDef) with_sql_layout(layout SQLTableLayout) !TableDef {
	if layout.aliases.len != table.columns.len {
		return error('invalid SQL column alias count for table ${table.name}')
	}
	mut aliases := map[string]bool{}
	for alias in layout.aliases {
		if alias == '' || alias in aliases {
			return error('invalid or duplicate SQL column name on ${table.name}: ${alias}')
		}
		aliases[alias] = true
	}
	if layout.row.slots.len > 0 {
		if layout.row.minimum <= 0 || layout.row.minimum > layout.row.slots.len {
			return error('invalid physical column count for table ${table.name}')
		}
		mut seen := map[string]bool{}
		for name in layout.row.slots {
			if name != '' {
				if name in seen || !table.has_column(name) {
					return error('invalid physical column slot for ${table.name}: ${name}')
				}
				seen[name] = true
			}
		}
		if seen.len != table.columns.len {
			return error('physical column slots do not cover table ${table.name}')
		}
	}
	for slot, conversion in layout.row.casts {
		destination := slot.int()
		if slot != destination.str() || destination < layout.row.minimum
			|| destination >= layout.row.slots.len
			|| conversion.inputs.any(it.slot < 0 || it.slot >= destination)
			|| (conversion.expression == '' && conversion.inputs.len != 1) {
			return error('invalid historical cast slot for ${table.name}')
		}
	}
	for name, encoded in layout.row.missing {
		if layout.row.slots.index(name) < layout.row.minimum || name == '' {
			return error('invalid historical default slot for ${table.name}.${name}')
		}
		column := table.column(name)!
		_ = TypedValueEncoder.decode_value(encoded, column.typ)!
	}
	return TableDef{
		...table
		sql_layout:         layout.row
		sql_column_aliases: layout.aliases
	}
}

fn (codec TypedRowCodec) sql_layout_selection(names []string) !map[string]ColumnDef {
	mut selected := map[string]ColumnDef{}
	if names.len == 0 {
		for col in codec.table.columns {
			selected[col.name] = col
		}
	} else {
		for name in names {
			selected[name] = codec.table.column(name)!
		}
	}
	return selected
}

fn (codec TypedRowCodec) encode_sql_layout_row(row TypedRowData, names []string) ![]u8 {
	selected := codec.sql_layout_selection(names)!
	slots := codec.table.sql_layout.slots
	mut out := ByteWriter{
		buf: []u8{cap: 4 + slots.len * 5}
	}
	out.write_u32(u32(slots.len))
	for name in slots {
		column := selected[name] or {
			out.write_u8(0)
			out.write_u32(0)
			continue
		}
		value := row.values[name] or { ColumnValue(NullValue{}) }
		if value is NullValue {
			if !column.nullable {
				return sql_constraint_error('23502', 'column ${name} requires a value')
			}
			out.write_u8(0)
			out.write_u32(0)
			continue
		}
		validate_column_width(column, value)!
		out.write_u8(1)
		out.write_u32(u32(estimated_encoded_value_len(value, column.typ)))
		write_encoded_value(mut out, value, column.typ)!
	}
	return out.owned_bytes()
}

fn (codec TypedRowCodec) decode_sql_layout_row(data []u8, names []string) !TypedRowData {
	return codec.decode_selected_layout(data, codec.sql_layout_selection(names)!)
}

fn (codec TypedRowCodec) decode_selected_layout(data []u8, selected map[string]ColumnDef) !TypedRowData {
	if data.len < 4 {
		return error('typed row payload too short')
	}
	layout := codec.table.sql_layout
	count := int(read_u32_le(data[..4]))
	if count < layout.minimum || count > layout.slots.len {
		return error('typed row payload column count mismatch')
	}
	mut cursor := 4
	mut row := TypedRowData.new()
	mut raw_fields := if layout.casts.len > 0 {
		[]SQLHistoricalField{len: count}
	} else {
		[]SQLHistoricalField{}
	}
	for i, name in layout.slots {
		column := selected[name] or { ColumnDef{} }
		if i >= count {
			if column.name != '' {
				row.set(name, codec.sql_historical_value(i, column, layout.missing[name],
					raw_fields)!)
			}
			continue
		}
		if cursor + 5 > data.len {
			return error('typed row payload truncated')
		}
		present := data[cursor]
		length := int(read_u32_le(data[cursor + 1..cursor + 5]))
		cursor += 5
		if present > 1 || (present == 0 && length != 0) || length < 0 || length > data.len - cursor {
			return error('invalid typed row payload field')
		}
		if raw_fields.len > 0 && present != 0 {
			raw_fields[i] = SQLHistoricalField{ present: true, data: data[cursor..cursor + length] }
		}
		if column.name != '' {
			if present == 0 {
				row.set_null(column.name)
			} else {
				row.set(name, TypedValueEncoder.decode_value(data[cursor..cursor + length],
					column.typ)!)
			}
		}
		cursor += length
	}
	if cursor != data.len {
		return error('typed row payload trailing bytes')
	}
	return row
}

fn validate_layout_tree(tree Tree, table TableDef) ! {
	if tree.root.cid == '' {
		return
	}
	codec := TypedRowCodec.new(table)
	required := table.columns.filter(!it.nullable).map(it.name)
	mut cursor := TableView.new(tree, table.storage_name()).raw_cursor([]u8{}, 0)!
	for {
		row := cursor.next() or {
			if err.msg() == 'iterator exhausted' {
				break
			}
			return err
		}
		decoded := codec.decode(row.value)!
		for name in required {
			if decoded.get(name)! is NullValue {
				return sql_constraint_error('23502', 'column ${name} contains NULL')
			}
		}
	}
	if table.primary_key.any(table.sql_layout.slots.index(it).str() in table.sql_layout.casts) {
		view := TableView.new(tree, table.storage_name())
		_ = constraint_keys(view, table, table.primary_key_columns()!, 'PRIMARY KEY')!
	}
}

fn (mut repository PersistentRepository) validate_sql_layout_publication(branch string, commit_cid string, current Repository, old_catalog []u8, updated_catalog []u8) ! {
	catalog := if updated_catalog.len > 0 { updated_catalog } else { old_catalog }
	if !catalog.bytestr().contains(sql_layout_extension) {
		return
	}
	specs := cached_catalog_from_data_readonly(catalog)!.catalog
	mut changed := []TableDef{}
	mut evolved := []TableDef{}
	mut previous := map[string]TypedTableSpec{}
	if updated_catalog.len > 0 {
		previous = cached_catalog_from_data_readonly(old_catalog)!.catalog
	}
	for _, spec in specs {
		table := spec.table
		if table.sql_layout.slots.len == 0 {
			continue
		}
		evolved << table
		if updated_catalog.len > 0 {
			old := previous[table.name] or {
				changed << table
				continue
			}
			if table.sql_layout.slots != old.table.sql_layout.slots
				|| table.columns.map(it.nullable) != old.table.columns.map(it.nullable) {
				changed << table
			}
		}
	}
	repository.validate_commit_layouts(commit_cid, evolved)!
	if changed.len == 0 {
		return
	}
	for other, head in current.branches {
		if other == branch || head == '' || head == commit_cid {
			continue
		}
		if (repository.repo.branches[other] or { '' }) != head {
			return error_with_code('40001: branch ${other} changed during table layout validation', 40001)
		}
		repository.validate_commit_layouts(head, changed) or {
			return error_with_code('branch ${other}: ${err.msg()}', err.code())
		}
	}
}

fn (mut repository PersistentRepository) validate_commit_layouts(commit_cid string, tables []TableDef) ! {
	if tables.len == 0 || commit_cid == '' {
		return
	}
	commit := repository.commit_store.get(commit_cid)!
	if commit.root_cid == '' {
		return
	}
	mut trees := map[string]Tree{}
	for table in tables {
		root := typed_index_reader_row_root_cid(commit, table.storage_name(), commit.root_cid)
		tree := trees[root] or {
			next := Tree.load(root, mut repository.node_store)!
			trees[root] = next
			next
		}
		validate_layout_tree(tree, table)!
	}
}

pub fn (table TableDef) sql_primary_constraint_name() string {
	return table.sql_primary_constraint
}
