module storage

// Adding a logical key preserves the opaque physical row addresses and existing
// index entries. Validate all existing rows before replacing the staged schema.
pub fn (mut session TransactionSession) stage_sql_primary_key(table_name string, name string, keys []string) ! {
	spec := session.table_spec(table_name)!
	if spec.table.primary_key.len != 0 {
		return sql_constraint_error('42P16', 'multiple primary keys on ${table_name}')
	}
	if session.sql_constraints(table_name).any(it.name == name) || name in spec.index_names() {
		return sql_constraint_error('42710', 'constraint already exists: ${name}')
	}
	columns := constraint_columns(spec.table, keys)!
	for column in columns {
		if column.typ !in [.i64_, .bool_, .string_] || column.sql_fixed_kind != .none
			|| column.sql_temporal_kind != .none {
			return sql_constraint_error('0A000', 'unsupported primary key type on ${column.name}')
		}
	}
	mut cursor := session.table_cursor(table_name, []u8{}, 0)!
	mut seen := map[string]bool{}
	for {
		row, found := cursor.next_row()!
		if !found {
			break
		}
		key, complete := sql_constraint_key(row.data, columns)!
		if !complete {
			return sql_constraint_error('23502', 'null value in primary key ${name}')
		}
		if key in seen {
			return sql_constraint_error('23505', 'duplicate key violates primary key ${name}')
		}
		seen[key] = true
	}
	table := TableDef{
		...spec.table
		columns:                spec.table.columns.map(if it.name in keys {
			ColumnDef{ ...it, nullable: false }
		} else {
			it
		})
		primary_key:            keys.clone()
		sql_primary_constraint: name
	}
	next := TypedTableSpec{ ...spec, table: table }
	session.replace_staged_table_spec(next, session.working_set.tx.current_tree())!
}

pub fn sql_primary_key(table TableDef, row TypedRowData) ![]u8 {
	mut parts := []string{}
	for column in table.primary_key_columns()! {
		value := row.get(column.name)!
		if value is NullValue {
			return error('23502: primary key column ${column.name} is NULL')
		}
		if table.primary_key.len == 1 {
			match value {
				string { return value.bytes() }
				i64 { return value.str().bytes() }
				bool { return value.str().bytes() }
				[]u8 { return value.clone() }
				else {}
			}
		}
		parts << TypedValueEncoder.encode_value(value, column.typ)!.hex()
	}
	return parts.join('/').bytes()
}
