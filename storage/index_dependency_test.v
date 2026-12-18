module storage

fn dependency_row(code string, label string, detail string) TypedRowData {
	mut row := TypedRowData.new()
	row.set('id', 'a')
	row.set('kind', 'k')
	row.set('code', code)
	row.set('label', label)
	row.set('detail', detail)
	return row
}

fn dependency_view(indexes []SchemaIndexDef) !TypedIndexedSchemaView {
	table := TableDef.new('events', [
		ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('kind', .string_, false)!,
		ColumnDef.new('code', .string_, false)!,
		ColumnDef.new('label', .string_, false)!,
		ColumnDef.new('detail', .string_, false)!,
	], ['id'])!
	schema := TypedSchemaView.new(TableView.new(Tree{}, 'events'), TypedRowCodec.new(table))
	return TypedIndexedSchemaView.new(schema, indexes)
}

fn test_equal_length_updates_preserve_all_index_dependencies() ! {
	cfg := ChunkConfig.default()
	key := 'a'.bytes()
	for index in [
		SchemaIndexDef.covering('full', 'kind')!,
		SchemaIndexDef.covering_projected('partial', 'kind', ['label'])!,
		SchemaIndexDef{ name: 'pair', column: 'kind', key_columns: ['kind', 'code'] },
	] {
		empty := dependency_view([index])!
		initial := empty.put(key, dependency_row('x', 'old', 'one'), cfg)!
		changed := dependency_row('y', 'new', 'two')
		expected := empty.put(key, changed, cfg)!
		actual := initial.put(key, changed, cfg)!
		assert actual.schema.table.tree.items()! == expected.schema.table.tree.items()!
	}
}

fn test_split_delta_and_batch_match_last_write_for_repeated_keys() ! {
	cfg := ChunkConfig.default()
	key := 'a'.bytes()
	empty := dependency_view([
		SchemaIndexDef.covering_projected('partial', 'kind', ['label'])!,
		SchemaIndexDef{ name: 'pair', column: 'kind', key_columns: ['kind', 'code'] },
	])!
	initial := empty.put(key, dependency_row('x', 'old', 'one'), cfg)!
	changed := dependency_row('y', 'new', 'two')
	expected := empty.put(key, changed, cfg)!.schema.table.tree.items()!
	mut writes := TypedWriteSet.new()
	writes.put_with_change_context('events', key, dependency_row('z', 'new', 'one'), [
		'code',
		'label',
	], true)
	writes.put_with_change_context('events', key, changed, ['code', 'detail'], true)
	ops := writes.operations()
	delta := initial.apply_write_ops_split_delta(ops, cfg)!
	assert delta.materialize_mixed_tree(cfg)!.items()! == expected
	batch := initial.apply_write_ops_split_batched(ops, cfg)!
	assert batch.materialize_mixed_tree(cfg)!.items()! == expected
}

fn test_map_updates_refresh_covering_payload_even_when_index_key_is_stable() ! {
	empty := dependency_view([SchemaIndexDef.covering_projected('partial', 'kind', ['label'])!])!
	key := 'a'.bytes()
	for detailed in [true, false] {
		cfg := ChunkConfig{ detailed_timings: detailed }
		initial := empty.put(key, dependency_row('x', 'old', 'one'), cfg)!
		changed := dependency_row('x', 'new', 'one')
		expected := empty.put(key, changed, cfg)!
		ops := [TypedWriteOp{ table_name: 'events', primary_key: key, row: changed }]
		actual := initial.apply_write_ops_with_map(ops, initial.schema.table.tree.items()!, 0, cfg)!
		assert actual.view.schema.table.tree.items()! == expected.schema.table.tree.items()!
	}
}
