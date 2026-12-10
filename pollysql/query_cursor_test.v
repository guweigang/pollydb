module pollysql

import os
import storage
import time
import vsql

fn test_query_cursor_pins_snapshot_until_close_and_exhaustion() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-result-cursor-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut first := open(root, 'main', 'main')!
	defer {
		first.close()
	}
	mut other := open(root, 'main', 'main')!
	defer {
		other.close()
	}
	first.query('CREATE TABLE items (id BIGINT, PRIMARY KEY (id))')!
	first.query('INSERT INTO items VALUES (1), (2)')!
	mut prepared := first.prepare('SELECT id FROM items WHERE id >= :threshold_value')!
	mut cursor := prepared.query_cursor({
		'threshold_value': vsql.new_bigint_value(1)
	})!
	assert cursor.columns.map(it.name.sub_entity_name) == ['ID']
	mut rejected := false
	first.query('SELECT id FROM items') or {
		assert err.code() == vsql.sqlstate_to_int('55000')
		rejected = true
	}
	assert rejected
	other.query('INSERT INTO items VALUES (3)')!

	row, found := cursor.next()!
	assert found && row.get_int('ID')! == 1
	second, more := cursor.next()!
	assert more && second.get_int('ID')! == 2
	_, exhausted := cursor.next()!
	assert !exhausted
	assert first.query('SELECT id FROM items WHERE id = 3')!.columns.len == 1

	cursor = first.query_cursor('SELECT id FROM items')!
	cursor.close()
	cursor.close()
	_, closed := cursor.next()!
	assert !closed
	first.query('BEGIN')!
	first.query('INSERT INTO items VALUES (4)')!
	cursor = first.query_cursor('SELECT id FROM items WHERE id = 4')!
	staged, has_staged := cursor.next()!
	assert has_staged && staged.get_int('ID')! == 4
	cursor.close()
	first.query('COMMIT')!
	mut committed := other.query('SELECT id FROM items WHERE id = 4')!
	assert (committed.next() or { panic('missing committed row') }).get_int('ID')! == 4

	mut buffered := first.query_cursor('SELECT id FROM items ORDER BY id DESC')!
	first.query('SELECT id FROM items FETCH FIRST 1 ROW ONLY')!
	buffered_row, buffered_found := buffered.next()!
	assert buffered_found && buffered_row.get_int('ID')! == 4
	buffered.close()

	cursor = first.query_cursor('SELECT id FROM items FETCH FIRST 1 ROW ONLY')!
	_, limited := cursor.next()!
	assert limited
	first.query('SELECT id FROM items FETCH FIRST 1 ROW ONLY')!

	cursor = first.query_cursor('SELECT id FROM items')!
	first.close()
	_, closed_by_connection := cursor.next()!
	assert !closed_by_connection
}

fn test_query_cursor_propagates_late_errors_and_releases_snapshot() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-result-error-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('docs', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('body', .markdown_, true)!,
	], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [])!)!
	native := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	mut first_row := storage.TypedRowData.new()
	first_row.set('id', i64(1))
	first_row.set_null('body')
	writes.put('docs', '1'.bytes(), first_row)
	mut second_row := storage.TypedRowData.new()
	second_row.set('id', i64(2))
	second_row.set('body', storage.MarkdownRef{ doc_root_id: 'missing-doc', source_hash: 'missing-source' })
	writes.put('docs', '2'.bytes(), second_row)
	native.apply_write_set(mut db, writes, storage.ChunkConfig.default(), storage.CommitMeta{
		message: 'late read error fixture'
	})!
	db.close()!

	mut connection := open(root, 'main', 'main')!
	defer {
		connection.close()
	}
	mut cursor := connection.query_cursor('SELECT id FROM docs')!
	row, found := cursor.next()!
	assert found && row.get_int('ID')! == 1
	mut failed := false
	cursor.next() or {
		assert err.msg().contains('markdown') && err.msg().contains('.md'), err.msg()
		failed = true
	}
	assert failed
	_, closed := cursor.next()!
	assert !closed
	connection.query('SELECT id FROM docs FETCH FIRST 1 ROW ONLY')!

	connection.query('BEGIN')!
	cursor = connection.query_cursor('SELECT id FROM docs')!
	cursor.next()!
	failed = false
	cursor.next() or {
		failed = true
	}
	assert failed
	mut aborted := false
	connection.query('COMMIT') or {
		assert err.code() == vsql.sqlstate_to_int('25P02'), err.msg()
		aborted = true
	}
	assert aborted
	connection.query('ROLLBACK')!
}
