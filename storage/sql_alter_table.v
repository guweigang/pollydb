module storage

fn sql_alter_layout(table TableDef, aliases []string) SQLTableLayout {
	return SQLTableLayout{
		row:     if table.sql_layout.slots.len == 0 {
			SQLRowLayout{ minimum: table.columns.len, slots: table.columns.map(it.name) }
		} else {
			SQLRowLayout{
				minimum: table.sql_layout.minimum
				slots:   table.sql_layout.slots.clone()
				missing: table.sql_layout.missing.clone()
				casts:   table.sql_layout.casts.clone()
			}
		}
		aliases: aliases.clone()
	}
}

pub fn (mut session TransactionSession) stage_sql_rename_table(name string, schema string, entity string, aliases []string) ! {
	session.validate_view_table_drop(name)!
	spec := session.table_spec(name)!
	table := spec.table.with_sql_name(schema, entity).with_sql_layout(SQLTableLayout{
		row:     spec.table.sql_layout
		aliases: aliases
	})!
	next := TypedTableSpec{ ...spec, table: table }
	session.replace_staged_table_spec(next, session.working_set.tx.current_tree())!
}

pub fn (mut session TransactionSession) stage_sql_add_column(name string, column ColumnDef, aliases []string, backfill ColumnValue) ! {
	spec := session.table_spec(name)!
	if spec.table.has_column(column.name) {
		return sql_constraint_error('42701', 'column already exists: ${column.name}')
	}
	mut columns := spec.table.columns.clone()
	columns << column
	layout := sql_alter_layout(spec.table, aliases)
	mut slots := layout.row.slots.clone()
	slots << column.name
	mut visible := layout.aliases.clone()
	visible << column.name
	mut missing := layout.row.missing.clone()
	if backfill !is NullValue {
		missing[column.name] = TypedValueEncoder.encode_value(backfill, column.typ)!
	}
	next := TypedTableSpec.new(TableDef{
		...spec.table
		columns: columns
	}.with_sql_layout(SQLTableLayout{
		row:     SQLRowLayout{ minimum: layout.row.minimum, slots: slots, missing: missing, casts: layout.row.casts }
		aliases: visible
	})!, spec.indexes)!
	tree := session.working_set.tx.current_tree()
	if !column.nullable {
		validate_layout_tree(tree, next.table)!
	}
	session.replace_staged_table_spec(next, tree)!
}

pub fn (mut session TransactionSession) stage_sql_set_nullable(name string, column_name string, aliases []string, nullable bool) ! {
	spec := session.table_spec(name)!
	column := spec.table.column(column_name)!
	if nullable && column_name in spec.table.primary_key {
		return sql_constraint_error('2BP01', 'primary key column ${column_name} must remain NOT NULL')
	}
	if column.nullable == nullable {
		return
	}
	columns := spec.table.columns.map(if it.name == column_name {
		ColumnDef{ ...it, nullable: nullable }
	} else {
		it
	})
	table := TableDef{ ...spec.table, columns: columns }.with_sql_layout(sql_alter_layout(spec.table,
		aliases))!
	tree := session.working_set.tx.current_tree()
	if !nullable {
		validate_layout_tree(tree, table)!
	}
	session.replace_staged_table_spec(TypedTableSpec{ ...spec, table: table }, tree)!
}

fn guard_sql_column_change(database PersistentDatabase, spec TypedTableSpec, column ColumnDef, renaming bool) ! {
	table := spec.name()
	name := column.name
	for _, projection in database.projectors {
		if projection.table_name == table && projection.column_name == name {
			return sql_constraint_error('2BP01', 'column ${name} has an aggregate projection')
		}
	}
	for _, capability in database.memory_capabilities {
		if capability.table_name == table && capability.column_name == name {
			return sql_constraint_error('2BP01', 'column ${name} has a memory capability')
		}
	}
	if renaming && column.aggregate != .none {
		return sql_constraint_error('2BP01', 'column ${name} has a native aggregate')
	}
	for index in spec.indexes {
		if (index.indexes_column(name) || name in index.stored_columns)
			&& (index.is_fts() || index.is_embedding() || index.is_field_selector()) {
			return sql_constraint_error('2BP01', 'column ${name} is used by native capability ${index.name}')
		}
	}
}

pub fn (mut session TransactionSession) stage_sql_rename_column(database PersistentDatabase, table_name string, old_name string, new_name string, aliases []string) ! {
	session.validate_view_table_drop(table_name)!
	spec := session.table_spec(table_name)!
	old_column := spec.table.column(old_name)!
	guard_sql_column_change(database, spec, old_column, true)!
	if spec.table.has_column(new_name) {
		return sql_constraint_error('42701', 'column already exists: ${new_name}')
	}
	layout := sql_alter_layout(spec.table, aliases)
	mut visible := layout.aliases.clone()
	mut missing := layout.row.missing.clone()
	if value := missing[old_name] {
		missing.delete(old_name)
		missing[new_name] = value
	}
	mut columns := []ColumnDef{cap: spec.table.columns.len}
	for i, column in spec.table.columns {
		if column.name == old_name {
			visible[i] = new_name
			columns << ColumnDef{ ...column, name: new_name }
		} else {
			columns << column
		}
	}
	table := TableDef{
		...spec.table
		columns:     columns
		primary_key: rename_sql_column_names(spec.table.primary_key, old_name, new_name)
	}.with_sql_layout(SQLTableLayout{
		row:     SQLRowLayout{
			minimum: layout.row.minimum
			slots:   rename_sql_column_names(layout.row.slots, old_name, new_name)
			missing: missing
			casts:   layout.row.casts
		}
		aliases: visible
	})!
	indexes := spec.indexes.map(SchemaIndexDef{
		...it
		column:         if it.column == old_name { new_name } else { it.column }
		stored_columns: rename_sql_column_names(it.stored_columns, old_name, new_name)
		key_columns:    rename_sql_column_names(it.key_columns, old_name, new_name)
	})
	next := TypedTableSpec.new(table, indexes)!
	mut constraints := session.sql_table_constraints.clone()
	for owner, definitions in session.sql_table_constraints {
		constraints[owner] = definitions.map(SQLConstraint{
			...it
			columns:            if owner == table_name {
				rename_sql_column_names(it.columns, old_name, new_name)
			} else {
				it.columns
			}
			referenced_columns: if it.referenced_table == table_name {
				rename_sql_column_names(it.referenced_columns, old_name, new_name)
			} else {
				it.referenced_columns
			}
		})
	}
	mut specs := session.working_set.tx.specs.clone()
	specs[table_name] = next
	validate_sql_constraint_catalog(constraints, specs)!
	session.replace_staged_table_spec(next, session.working_set.tx.current_tree())!
	session.sql_table_constraints = constraints
}

fn rename_sql_column_names(names []string, old_name string, new_name string) []string {
	return names.map(if it == old_name { new_name } else { it })
}

pub fn (mut session TransactionSession) stage_sql_drop_column(database PersistentDatabase, table_name string, name string, aliases []string, cascade bool, cfg ChunkConfig) ! {
	session.validate_view_table_drop(table_name)!
	spec := session.table_spec(table_name)!
	column := spec.table.column(name)!
	if name in spec.table.primary_key {
		return sql_constraint_error('2BP01', 'cannot drop primary key column ${name}')
	}
	guard_sql_column_change(database, spec, column, false)!
	layout := sql_alter_layout(spec.table, aliases)
	mut missing := layout.row.missing.clone()
	missing.delete(name)
	mut visible := []string{}
	for i, current in spec.table.columns {
		if current.name != name {
			visible << layout.aliases[i]
		}
	}
	table := TableDef{
		...spec.table
		columns: spec.table.columns.filter(it.name != name)
	}.with_sql_layout(SQLTableLayout{
		row:     SQLRowLayout{
			minimum: layout.row.minimum
			slots:   rename_sql_column_names(layout.row.slots, name, '')
			missing: missing
			casts:   layout.row.casts
		}
		aliases: visible
	})!
	mut kept := []SchemaIndexDef{}
	mut removed := []SchemaIndexDef{}
	for index in spec.indexes {
		if index.indexes_column(name) || name in index.stored_columns {
			if !cascade {
				return sql_constraint_error('2BP01', 'column ${name} is used by index ${index.name}')
			}
			removed << index
		} else {
			kept << index
		}
	}
	mut constraints := session.sql_table_constraints.clone()
	for owner, definitions in session.sql_table_constraints {
		mut remaining := []SQLConstraint{}
		for definition in definitions {
			if (owner == table_name && name in definition.columns)
				|| (definition.referenced_table == table_name && name in definition.referenced_columns) {
				if !cascade {
					return sql_constraint_error('2BP01', 'column ${name} is used by constraint ${owner}.${definition.name}')
				}
			} else {
				remaining << definition
			}
		}
		if remaining.len == 0 {
			constraints.delete(owner)
		} else {
			constraints[owner] = remaining
		}
	}
	next := TypedTableSpec.new(table, kept)!
	mut specs := session.working_set.tx.specs.clone()
	specs[table_name] = next
	validate_sql_constraint_catalog(constraints, specs)!
	mut tree := session.working_set.tx.current_tree()
	for index in removed {
		tree = rewrite_sql_index(tree, spec.table, index, false, cfg)!
	}
	session.replace_staged_table_spec(next, tree)!
	session.sql_table_constraints = constraints
}
