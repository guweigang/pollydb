module storage

// stage_create_sql_index backfills an ordinary secondary index using the
// current working set, including rows already staged by this transaction.
pub fn (mut session TransactionSession) stage_create_sql_index(table_name string, name string, columns []string, cfg ChunkConfig) ! {
	spec := session.table_spec(table_name)!
	if name in spec.index_names() {
		return error_with_code('index already exists: ${name}', 42710)
	}
	if name.contains('|') {
		return error_with_code('index name cannot contain "|"', 42601)
	}
	if columns.len == 0 {
		return sql_constraint_error('42601', 'index requires at least one column')
	}
	base := SchemaIndexDef.new(name, columns[0])!
	index := if columns.len > 1 {
		SchemaIndexDef{ ...base, key_columns: columns.clone() }
	} else {
		base
	}
	mut indexes := spec.indexes.clone()
	indexes << index
	next := TypedTableSpec.new(spec.table, indexes)!
	tree := rewrite_sql_index(session.working_set.transaction().current_tree(), spec.table,
		index, true, cfg)!
	session.replace_staged_table_spec(next, tree)!
	session.rebuilt_sql_indexes[sql_index_readiness_name(next, index)] = true
}

pub fn (mut session TransactionSession) stage_drop_sql_index(table_name string, name string, cfg ChunkConfig) ! {
	if name.contains('|') {
		return error_with_code('index name cannot contain "|"', 42601)
	}
	spec := session.table_spec(table_name)!
	for index in spec.indexes {
		if index.name != name {
			continue
		}
		if index.is_fts() || index.is_embedding() || index.is_field_selector() {
			return error('index is managed by a native PollyDB capability: ${name}')
		}
		next := TypedTableSpec.new(spec.table, spec.indexes.filter(it.name != name))!
		tree := rewrite_sql_index(session.working_set.transaction().current_tree(), spec.table,
			index, false, cfg)!
		session.replace_staged_table_spec(next, tree)!
		session.rebuilt_sql_indexes.delete(sql_index_readiness_name(spec, index))
		return
	}
	return error_with_code('index does not exist: ${name}', 42704)
}

fn (mut session TransactionSession) replace_staged_table_spec(spec TypedTableSpec, tree Tree) ! {
	mut specs := session.working_set.specs.clone()
	for mut previous in specs {
		if previous.name() == spec.name() {
			previous = spec
			break
		}
	}
	tx := new_typed_transaction_with_specs(tree, specs)!
	session.working_set.specs = specs
	session.working_set.tx = tx
	for mut created in session.new_tables {
		if created.name() == spec.name() {
			created = spec
			return
		}
	}
	session.updated_tables[spec.name()] = spec
}

fn rewrite_sql_index(tree Tree, table TableDef, index SchemaIndexDef, rebuild bool, cfg ChunkConfig) !Tree {
	if tree.root.cid == '' {
		return tree
	}
	view := IndexView.new(tree, table.storage_name(), index.name)
	prefix := view.entry_prefix()
	mut existing := tree.raw_cursor(prefix, prefix_upper_bound(prefix)!, 0)!
	mut mutations := map[string]Mutation{}
	for {
		entry := existing.next() or {
			if err.msg() == 'iterator exhausted' {
				break
			}
			return err
		}
		mutations[entry.key.bytestr()] = Mutation{ op: .delete, key: entry.key }
	}

	if rebuild {
		codec := TypedRowCodec.new(table)
		column := index.value_column(table)!
		mut rows := TableView.new(tree, table.storage_name()).raw_cursor([]u8{}, 0)!
		for {
			raw := rows.next() or {
				if err.msg() == 'iterator exhausted' {
					break
				}
				return err
			}
			row := codec.decode(raw.value)!
			value, indexed := typed_index_value_lookup(row, index, table)!
			if !indexed {
				continue
			}
			index_key := encode_index_value_without_validation(value, column)!
			key := view.key_for(index_key, raw.primary_key)
			mutations[key.bytestr()] = Mutation{
				op:    .put
				key:   key
				value: typed_index_stored_value(index, codec, row, raw.value)!
			}
		}
	}
	return tree.apply_mutations(mutations.values(), cfg)!.tree
}
