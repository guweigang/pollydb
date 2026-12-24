module storage

import os
import time
import vsql

fn test_parsed_catalog_cache_isolates_mutations_and_reuses_entries() ! {
	root := os.join_path(os.temp_dir(), 'pollytree-parsed-catalog-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := PersistentDatabase.init(root, 'main')!
	table := TableDef.new_sql('items', [
		ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('qty', .i64_, false)!,
	], ['id'])!
	db.register_table(TypedTableSpec.new(table, [])!)!
	db.close()!

	raw := read_catalog_snapshot(root)!
	mut first, _, _, _ := catalog_from_data(raw)!
	assert 'items' in first
	assert parsed_catalog_cache_len() >= 1
	// Mutating the returned map must not corrupt the cached entry.
	first.delete('items')

	second, _, _, _ := catalog_from_data(raw)!
	assert 'items' in second
	readonly := cached_catalog_from_data_readonly(raw)!
	assert 'items' in readonly.catalog
}

fn test_transaction_session_incremental_row_writes_commit_and_savepoint() ! {
	root := os.join_path(os.temp_dir(), 'pollytree-inc-commit-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := PersistentDatabase.init(root, 'main')!
	table := TableDef.new_sql('docs', [
		ColumnDef.new('ID', .string_, false)!,
		ColumnDef.new('QTY', .i64_, false)!,
	], ['ID'])!
	spec := TypedTableSpec.new(table, [])!
	db.register_table(spec)!
	mut setup := db.open_session('main')!.begin_working_set(mut db)!
	setup.stage_sql_constraints('docs', [
		SQLConstraint{
			name:             'qty_positive'
			columns:          ['QTY']
			check_aliases:    ['QTY']
			check_expression: 'QTY > 0'
			check_table:      vsql.Identifier{
				catalog_name: 'POLLYDB'
				schema_name:  'PUBLIC'
				entity_name:  'DOCS'
			}
		},
	])!
	setup.commit(mut db, CommitMeta{ author: 'test', message: 'constraint' })!
	db.close()!

	mut writable := PersistentDatabase.open_with_journal(root, 'main')!
	defer {
		writable.close_without_checkpoint()
	}
	mut tx := writable.open_session('main')!.begin_working_set(mut writable)!
	mut row1 := TypedRowData.new()
	row1.set('ID', 'a')
	row1.set('QTY', i64(10))
	tx.put_row('docs', 'a'.bytes(), row1, ChunkConfig.default())!
	assert tx.staged_row_writes.len == 1
	snap := tx.snapshot_for_savepoint()
	mut row2 := TypedRowData.new()
	row2.set('ID', 'b')
	row2.set('QTY', i64(20))
	tx.put_row('docs', 'b'.bytes(), row2, ChunkConfig.default())!
	assert tx.staged_row_writes.len == 2

	// Restoring savepoint restores staged_row_writes too.
	tx = snap
	assert tx.staged_row_writes.len == 1
	tx.commit(mut writable, CommitMeta{ author: 'test', message: 'valid write' })!
	assert tx.staged_row_writes.len == 0

	// Reopening via journal overlay must see committed row and reject CHECK violation.
	mut second := PersistentDatabase.open_with_journal(root, 'main')!
	defer {
		second.close_without_checkpoint()
	}
	mut tx2 := second.open_session('main')!.begin_working_set(mut second)!
	got := tx2.get_row('docs', 'a'.bytes())!
	assert got.data.get('QTY')! == ColumnValue(i64(10))

	mut bad := TypedRowData.new()
	bad.set('ID', 'c')
	bad.set('QTY', i64(0))
	if _ := tx2.put_row('docs', 'c'.bytes(), bad, ChunkConfig.default()) {
		assert false, 'expected CHECK constraint violation'
	}
}

fn test_chunk_buffers_keep_noscan_flag_under_gcboehm_opt() {
	bytes := []u8{len: 256}
	records := []ChunkIndexRecord{len: 16}
	$if gcboehm_opt ? {
		assert bytes.flags.has(.noscan_data)
		assert records.flags.has(.noscan_data)
	}
}
