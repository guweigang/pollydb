module storage

struct CrossColumn {
	column ColumnDef
	alias  string
	fill   []u8
}

fn cross_column_identity(table TableDef, name string, ancestors []string) string {
	slot := cross_slots(table).index(name)
	return if slot >= 0 && slot < ancestors.len && ancestors[slot] != '' {
		ancestors[slot]
	} else {
		name
	}
}

fn cross_columns(table TableDef, ancestors []string) map[string]CrossColumn {
	mut columns := map[string]CrossColumn{}
	for i, column in table.columns {
		columns[cross_column_identity(table, column.name, ancestors)] = CrossColumn{
			column: column
			alias:  table.sql_column_aliases[i] or { column.name }
			fill:   table.sql_layout.missing[column.name]
		}
	}
	return columns
}

fn cross_column_text(columns []CrossColumn) string {
	if columns.len == 0 { return '' }
	entry := columns[0]
	column := entry.column
	kind := match column.typ {
		.i64_ {
			if column.integer_bits == 16 {
				'SMALLINT'
			} else if column.integer_bits == 32 {
				'INTEGER'
			} else {
				'BIGINT'
			}
		}
		.string_ {
			if column.character_width > 0 {
				'${if column.fixed_characters { 'CHAR' } else { 'VARCHAR' }}(${column.character_width})'
			} else {
				'TEXT'
			}
		}
		.bool_ { 'BOOLEAN' }
		.blob_ { 'BLOB' }
		else { column.typ.str().trim_right('_').to_upper() }
	}
	mut definition := entry.alias + ' ' + kind
	if !column.nullable { definition += ' NOT NULL' }
	if entry.fill.len > 0 {
		value := TypedValueEncoder.decode_value(entry.fill, column.typ) or { return definition + ' DEFAULT' }
		definition += ' DEFAULT ' + cross_value_summary(value)
	}
	return definition
}

fn cross_slots(table TableDef) []string {
	return if table.sql_layout.slots.len == 0 {
		table.columns.map(it.name)
	} else {
		table.sql_layout.slots
	}
}

struct CrossColumnMerge {
	supported   bool
	unresolved  bool
	spec        TypedTableSpec
	constraints []SQLConstraint
}

fn merge_cross_columns(name string, base CrossMergeCatalog, local CrossMergeCatalog, upstream CrossMergeCatalog, decisions map[string]string, mut changes []CrossMergeChange) !CrossColumnMerge {
	b := base.tables[name] or { return CrossColumnMerge{} }
	l := local.tables[name] or { return CrossColumnMerge{} }
	r := upstream.tables[name] or { return CrossColumnMerge{} }
	for side in [l.table, r.table] {
		if side.storage_name() != b.table.storage_name()
			|| side.sql_schema != b.table.sql_schema || side.sql_entity != b.table.sql_entity
			|| side.sql_layout.casts.len > 0 || b.table.sql_layout.casts.len > 0 {
			return CrossColumnMerge{}
		}
		// Surviving positions carry the identity of a column through a rename.
		// A retired position cannot be reused as a new column.
		base_slots := cross_slots(b.table)
		side_slots := cross_slots(side)
		if side_slots.len < base_slots.len { return CrossColumnMerge{} }
		for i, slot in base_slots {
			if slot == '' && side_slots[i] != '' { return CrossColumnMerge{} }
		}
	}
	bc := base.meta.sql_table_constraints[name]
	lc := local.meta.sql_table_constraints[name]
	rc := upstream.meta.sql_table_constraints[name]
	if lc != rc && lc != bc && rc != bc { return CrossColumnMerge{} }
	if l.indexes != r.indexes && l.indexes != b.indexes && r.indexes != b.indexes {
		return CrossColumnMerge{}
	}
	indexes := if l.indexes == b.indexes { r.indexes } else { l.indexes }
	constraints := if lc == bc { rc } else { lc }
	ancestors := cross_slots(b.table)
	bcols := cross_columns(b.table, ancestors)
	lcols := cross_columns(l.table, ancestors)
	rcols := cross_columns(r.table, ancestors)
	if lcols.len != l.table.columns.len || rcols.len != r.table.columns.len {
		return CrossColumnMerge{}
	}
	if l.table.primary_key != r.table.primary_key && l.table.primary_key != b.table.primary_key && r.table.primary_key != b.table.primary_key {
		return CrossColumnMerge{}
	}
	if l.table.sql_primary_constraint != r.table.sql_primary_constraint
		&& l.table.sql_primary_constraint != b.table.sql_primary_constraint
		&& r.table.sql_primary_constraint != b.table.sql_primary_constraint {
		return CrossColumnMerge{}
	}
	primary_constraint := if l.table.sql_primary_constraint == b.table.sql_primary_constraint {
		r.table.sql_primary_constraint
	} else {
		l.table.sql_primary_constraint
	}
	keys := if l.table.primary_key == b.table.primary_key {
		r.table.primary_key
	} else {
		l.table.primary_key
	}
	mut seen := map[string]bool{}
	mut order := []string{}
	for table in [b.table, l.table, r.table] {
		for column in table.columns {
			id := cross_column_identity(table, column.name, ancestors)
			if id !in seen {
				seen[id] = true
				order << id
			}
		}
	}
	mut picked := map[string]CrossColumn{}
	mut unresolved := false
	for field in order {
		before := if entry := bcols[field] { [entry] } else { []CrossColumn{} }
		ours := if entry := lcols[field] { [entry] } else { []CrossColumn{} }
		theirs := if entry := rcols[field] { [entry] } else { []CrossColumn{} }
		key := name.bytes().hex() + ':' + field.bytes().hex()
		conflict := ours != theirs && ours != before && theirs != before
		if ours != theirs {
			changes << CrossMergeChange{
				key:      key
				table:    name
				field:    field
				base:     cross_column_text(before)
				local:    cross_column_text(ours)
				upstream: cross_column_text(theirs)
				conflict: conflict
			}
		}
		side := decisions[key]
		if conflict && side !in ['SOURCE', 'TARGET'] { unresolved = true }
		selected := if (conflict && side == 'SOURCE') || (!conflict && ours == before) {
			theirs
		} else {
			ours
		}
		if entry := selected[0] { picked[field] = entry }
	}
	if unresolved { return CrossColumnMerge{ supported: true, unresolved: true } }
	mut columns := []ColumnDef{}
	mut aliases := []string{}
	mut missing := map[string][]u8{}
	for field in order {
		if entry := picked[field] {
			columns << entry.column
			aliases << entry.alias
			if entry.fill.len > 0 { missing[entry.column.name] = entry.fill }
		}
	}
	mut slots := []string{}
	for field in ancestors {
		slots << if entry := picked[field] { entry.column.name } else { '' }
	}
	for field in order {
		if field !in ancestors {
			if entry := picked[field] { slots << entry.column.name }
		}
	}
	for key in keys {
		if !columns.any(it.name == key) {
			return error('a selected column is required by the primary key')
		}
	}
	table := TableDef{ ...b.table, columns: columns, primary_key: keys }.with_sql_layout(SQLTableLayout{
		row:                SQLRowLayout{
			minimum: if b.table.sql_layout.minimum > 0 {
				b.table.sql_layout.minimum
			} else {
				b.table.columns.len
			}
			slots:   slots
			missing: missing
		}
		aliases:            aliases
		primary_constraint: primary_constraint
	})!
	return CrossColumnMerge{
		supported:   true
		spec:        TypedTableSpec.new(table, indexes)!
		constraints: constraints
	}
}
