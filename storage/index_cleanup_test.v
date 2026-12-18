module storage

import os
import time

fn cleanup_event(id string, kind string, label string) TypedRowData {
	mut row := TypedRowData.new()
	row.set('id', id)
	row.set('kind', kind)
	row.set('label', label)
	return row
}

fn cleanup_fixture(n int) !(TypedTableSpec, Tree, Tree, map[string]map[string][]u8) {
	cfg := ChunkConfig.default()
	table := TableDef.new('events', [
		ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('kind', .string_, false)!,
		ColumnDef.new('label', .string_, false)!,
	], ['id'])!
	spec := TypedTableSpec.new(table, [
		SchemaIndexDef.covering_projected('projected', 'kind', ['label'])!,
		SchemaIndexDef{ name: 'pair', column: 'kind', key_columns: ['kind', 'label'] },
	])!
	codec := TypedRowCodec.new(table)
	view := TableView.new(Tree{}, 'events')
	empty := TypedIndexedSchemaView.new(TypedSchemaView.new(view, codec), spec.indexes)!
	mut ops := []TypedWriteOp{cap: n}
	for i in 0 .. n {
		id := '${i:06}'
		ops << TypedWriteOp{ table_name: 'events', primary_key: id.bytes(), row: cleanup_event(id, 'kind', 'old') }
	}
	base := empty.apply_write_ops(ops, cfg)!.view.schema.table.tree
	id := '${n / 2:06}'
	pk := id.bytes()
	next := base.put(KVPair{ key: view.key_for(pk), value: codec.encode(cleanup_event(id, 'kind', 'new'))! }, cfg)!
	return spec, base, next, {
		'events': {
			pk.hex(): pk
		}
	}
}

fn test_targeted_cleanup_matches_complete_rebuild() ! {
	cfg := ChunkConfig.default()
	spec, base, next, changed := cleanup_fixture(500)!
	removed := '000004'.bytes()
	added := [u8(0), 255, 124]
	view := TableView.new(Tree{}, 'events')
	codec := TypedRowCodec.new(spec.table)
	mut rows := changed.clone()
	rows['events'][removed.hex()] = removed
	rows['events'][added.hex()] = added
	tree := next.apply_mutations([Mutation.delete(view.key_for(removed)),
		Mutation.put(view.key_for(added), codec.encode(cleanup_event('added', 'new', 'v'))!)], cfg)!.tree
	actual := normalize_changed_indexes('', base, tree, [spec], rows, cfg, true)!
	all := collect_changed_typed_rows_exact([spec], Tree{}, tree)!
	all_removed := collect_changed_typed_rows_exact([spec], base, Tree{})!
	mut all_keys := all.clone()
	for k, pk in all_removed['events'] { all_keys['events'][k] = pk }
	expected, _ := rebuild_persistent_typed_indexes_for_changed_rows('', tree, [spec], all_keys, cfg)!
	assert actual.items()! == expected.items()!
	assert actual.root.cid == expected.root.cid
	assert normalize_changed_indexes('', base, actual, [spec], rows, cfg, true)!.root.cid == actual.root.cid
}

fn test_selector_cleanup_repeated_keys_overlap_buffered_and_transaction() ! {
	cfg := ChunkConfig.default()
	dir := os.join_path(os.vtmp_dir(), 'selector-cleanup-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	body := ColumnDef.new('body', .markdown_, false)!
	table := TableDef.new('notes', [ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('title', .string_, false)!, body], ['id'])!
	spec := TypedTableSpec.new(table, [SchemaIndexDef.markdown_value_covering('headings', 'body', 'heading_text:2')!])!
	db.register_table(spec)!
	session := db.open_session('main')!
	pk := 'n'.bytes()
	mut row := TypedRowData.new()
	row.set('id', 'n')
	row.set('title', 'old')
	row.set('body', ingest_external_field_value(mut db, body, '## Old\n\n## Shared\n')!)
	session.put_row(mut db, 'notes', pk, row, cfg, CommitMeta{ timestamp: 1 })!
	mut writes := TypedWriteSet.new()
	writes.delete('notes', pk)
	row.set('title', 'new')
	row.set('body', ingest_external_field_value(mut db, body, '## Shared\n\n## New\n')!)
	writes.put('notes', pk, row)
	db.apply_typed_write_set_buffered('main', writes, cfg, CommitMeta{ timestamp: 2 })!
	assert session.lookup_index(mut db, 'notes', 'headings', 'Old', 10)!.len == 0
	assert session.lookup_index(mut db, 'notes', 'headings', 'New', 10)!.len == 1
	shared := session.lookup_index(mut db, 'notes', 'headings', 'Shared', 10)!
	assert shared.len == 1
	assert shared[0].data.get('title')! == ColumnValue('new')
	mut tx := session.begin_working_set(mut db)!
	row.set('title', 'end')
	tx.put_row('notes', pk, row, cfg)!
	tx.commit(mut db, CommitMeta{ timestamp: 3 })!
	assert session.lookup_index(mut db, 'notes', 'headings', 'Shared', 10)![0].data.get('title')! == ColumnValue('end')
	// A raw commit can keep stale selector keys that the new row cannot identify.
	mut raw := db.tree_at_branch('main')!
	row.set('body', ingest_external_field_value(mut db, body, '## Different\n')!)
	raw = raw.put(KVPair{ key: encode_table_row_key('notes', pk), value: TypedRowCodec.new(table).encode(row)! }, cfg)!
	db.commit_to_branch('main', raw, CommitMeta{ timestamp: 4 })!
	row.set('title', 'final')
	session.put_row(mut db, 'notes', pk, row, cfg, CommitMeta{ timestamp: 5 })!
	assert session.lookup_index(mut db, 'notes', 'headings', 'Shared', 10)!.len == 0
	assert session.lookup_index(mut db, 'notes', 'headings', 'Different', 10)!.len == 1
	deleted := session.delete_row(mut db, 'notes', pk, cfg, CommitMeta{ timestamp: 6 })!
	assert deleted.update.snapshot.tree.root.cid == ''
	assert session.lookup_index(mut db, 'notes', 'headings', 'Shared', 10)!.len == 0
	mut store := MemoryNodeStore.new()
	assert Tree.suffix_scan_in_byte_store('', pk, pk, 10, mut store)!.len == 0
}

fn test_index_cleanup_benchmark() ! {
	if os.getenv('POLLY_BENCH_INDEX_CLEANUP') != '1' { return }
	cfg := ChunkConfig.default()
	for n in [1000, 10000] {
		spec, base, next, changed := cleanup_fixture(n)!
		expected, _ := rebuild_persistent_typed_indexes_for_changed_rows('', next, [spec], changed, cfg)!
		for trusted in [false, true] {
			mut us := []i64{}
			for i in 0 .. 12 {
				sw := time.new_stopwatch()
				actual := normalize_changed_indexes('', base, next, [spec], changed, cfg, trusted)!
				elapsed := sw.elapsed().microseconds()
				assert actual.root.cid == expected.root.cid
				if i > 0 { us << elapsed }
			}
			us.sort()
			eprintln('rows=${n} targeted=${trusted} p50_us=${us[5]} max_us=${us.last()}')
		}
	}
}

fn test_targeted_cleanup_removes_last_indexes() ! {
	cfg := ChunkConfig.default()
	spec, base, _, changed := cleanup_fixture(1)!
	only_indexes := base.delete(encode_table_row_key('events', '000000'.bytes()), cfg)!
	assert only_indexes.root.cid != ''
	assert normalize_changed_indexes('', base, only_indexes, [spec], changed, cfg, true)!.root.cid == ''
}
