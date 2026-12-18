module pollysql

import os
import storage
import time
import vsql

fn test_filtered_fetch_stops_before_unneeded_native_rows() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-scan-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('samples', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('body', .markdown_, true)!,
	], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [])!)!
	native := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for id in 1 .. 6 {
		mut row := storage.TypedRowData.new()
		row.set('id', i64(id))
		if id == 5 {
			row.set('body', storage.MarkdownRef{
				doc_root_id: 'missing-markdown-content'
				source_hash: 'missing-source'
			})
		} else {
			row.set_null('body')
		}
		writes.put('samples', id.str().bytes(), row)
	}
	native.apply_write_set(mut db, writes, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'cursor regression source' })!
	db.close()!

	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	mut query := sql.prepare('SELECT id FROM samples WHERE id > 1 OFFSET :offset_count ROWS FETCH FIRST :fetch_count ROWS ONLY')!
	params := {
		'offset_count': vsql.new_integer_value(1)
		'fetch_count':  vsql.new_integer_value(1)
	}
	mut rows := query.query(params)!
	assert (rows.next() or { panic('missing row from limited scan') }).get_int('ID')! == 3
	assert rows.next() == none
	rows = sql.query('SELECT id FROM samples FETCH FIRST 0 ROWS ONLY')!
	assert rows.next() == none

	sql.query('BEGIN')!
	rows = query.query(params)!
	assert (rows.next() or { panic('missing row from transaction scan') }).get_int('ID')! == 3
	assert rows.next() == none
	sql.query('ROLLBACK')!

	mut scanned_tail := false
	sql.query('SELECT id FROM samples WHERE id > 1') or {
		assert err.msg().contains('markdown') && err.msg().contains('.md'), err.msg()
		scanned_tail = true
	}
	assert scanned_tail
}

fn test_sql_cursor_uses_exact_index_keys_and_loads_projected_index_base_rows() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-index-cursor-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('measurements', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('name', .string_, false)!,
	], ['id'])!
	index := storage.SchemaIndexDef.covering_projected('by_id', 'id', ['id'])!
	spec := storage.TypedTableSpec.new(table, [index])!
	db.register_table(spec)!
	native := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for id in 1 .. 4 {
		mut row := storage.TypedRowData.new()
		row.set('id', i64(id))
		row.set('name', 'native ${id}')
		writes.put('measurements', 'native|${id}'.bytes(), row)
	}
	native.apply_write_set(mut db, writes, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'native index rows' })!
	assert native.equality_index_ready(mut db, spec, index)!
	db.close()!

	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	mut rows := sql.query('SELECT name FROM measurements WHERE id = 2')!
	assert (rows.next() or { panic('missing published indexed row') }).get_string('NAME')! == 'native 2'
	assert rows.next() == none
	sql.query('BEGIN')!
	sql.query("UPDATE measurements SET name = 'staged' WHERE id = 2")!
	rows = sql.query('SELECT name FROM measurements WHERE id = 2')!
	assert (rows.next() or { panic('missing staged indexed row') }).get_string('NAME')! == 'staged'
	assert rows.next() == none
	sql.query('ROLLBACK')!
}

fn test_sql_equality_scan_waits_for_branch_index_backfill() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-index-backfill-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('readings', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('score', .i64_, false)!,
	], ['id'])!
	cfg := storage.ChunkConfig{ ...storage.ChunkConfig.default(), enable_split_backed_working_set: true }
	db.register_table(storage.TypedTableSpec.new(table, [])!)!
	mut writes := storage.TypedWriteSet.new()
	for id, score in [i64(0), 9, 9] {
		mut row := storage.TypedRowData.new()
		row.set('id', i64(id + 1))
		row.set('score', score)
		writes.put('readings', (id + 1).str().bytes(), row)
	}
	db.apply_typed_write_set('main', writes, cfg, storage.CommitMeta{})!
	index := storage.SchemaIndexDef.covering_projected('by_score', 'score', ['id'])!
	spec := storage.TypedTableSpec.new(table, [index])!
	db.register_or_update_table(spec)!
	mut extra := storage.TypedRowData.new()
	extra.set('id', i64(4))
	extra.set('score', i64(9))
	mut extra_write := storage.TypedWriteSet.new()
	extra_write.put('readings', '4'.bytes(), extra)
	partial := db.apply_typed_write_set('main', extra_write, cfg, storage.CommitMeta{})!
	db.create_branch('before-backfill', partial.update.snapshot.commit.cid)!
	session := db.open_session('main')!
	assert !session.equality_index_ready(mut db, spec, index)!
	assert session.lookup_index(mut db, 'readings', 'by_score', i64(9), 0)!.len == 1
	db.close()!

	mut sql := open(root, 'main', 'main')!
	mut rows := sql.query('SELECT id FROM readings WHERE score = 9 ORDER BY id')!
	for id in 2 .. 5 {
		assert (rows.next() or { panic('incomplete scan before backfill') }).get_int('ID')! == id
	}
	assert rows.next() == none
	rows = sql.query('SELECT id FROM readings WHERE score = 9 FETCH FIRST 1 ROW ONLY')!
	assert rows.next() != none
	assert rows.next() == none
	sql.query('BEGIN')!
	sql.query('UPDATE readings SET score = 10 WHERE score = 9')!
	rows = sql.query('SELECT id FROM readings WHERE score = 10 ORDER BY id')!
	for id in 2 .. 5 {
		assert (rows.next() or { panic('incomplete UPDATE before backfill') }).get_int('ID')! == id
	}
	assert rows.next() == none
	sql.query('ROLLBACK')!
	sql.close()

	db = storage.open_database(root, 'main')!
	rebuilt := db.rebuild_indexes_at_branch('main', ['readings'], cfg)!
	assert rebuilt.snapshot.commit.virtual_roots.any(it.name == 'typed_split:readings:rows')
	main := db.open_session('main')!
	before := db.open_session('before-backfill')!
	assert main.equality_index_ready(mut db, spec, index)!
	assert !before.equality_index_ready(mut db, spec, index)!
	db.close()!

	sql = open(root, 'main', 'before-backfill')!
	mut before_range := sql.query('SELECT id FROM readings WHERE score>=9 ORDER BY score')!
	mut before_ids := []int{}
	for row in before_range { before_ids << row.get_int('ID')! }
	assert before_ids == [2, 3, 4]
	rows = sql.query('SELECT COUNT(*) AS hit_count FROM readings WHERE score = 9')!
	assert (rows.next() or { panic('missing branch count') }).get_int('HIT_COUNT')! == 3
	sql.close()

	sql = open(root, 'main', 'main')!
	mut after_range := sql.query('SELECT score FROM readings WHERE score>0 ORDER BY score DESC')!
	mut after_scores := []int{}
	for row in after_range { after_scores << row.get_int('SCORE')! }
	assert after_scores == [9, 9, 9]
	sql.query('DELETE FROM readings WHERE score = 9')!
	rows = sql.query('SELECT id FROM readings ORDER BY id')!
	assert (rows.next() or { panic('missing unmatched row') }).get_int('ID')! == 1
	assert rows.next() == none
	sql.close()

	db = storage.open_database(root, 'main')!
	assert db.open_session('main')!.equality_index_ready(mut db, spec, index)!
	tree := db.tree_at_branch('main')!
	db.commit_to_branch('main', tree, storage.CommitMeta{ message: 'raw tree publication' })!
	assert !db.open_session('main')!.equality_index_ready(mut db, spec, index)!
	db.close()!
}

fn test_unindexed_top_n_preserves_peers_filters_and_dynamic_limits() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-top-n-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut sql := create_database(root, CreateOptions{})!
	defer {
		sql.close()
	}
	sql.query_script('
		CREATE TABLE scores (id BIGINT PRIMARY KEY, score BIGINT);
		INSERT INTO scores VALUES (1,20),(2,NULL),(3,10),(4,20),(5,30),(6,20),(7,NULL),(8,40);
	')!
	base := 'SELECT id,score+1 AS points FROM scores WHERE id<8 ORDER BY '
	for clause, expected in {
		'points DESC NULLS LAST OFFSET 1 ROW FETCH FIRST 2 ROWS ONLY': [1,4]
		'points ASC NULLS FIRST, id DESC FETCH FIRST 4 ROWS ONLY': [7,2,3,6]
		'points DESC NULLS FIRST OFFSET 2 ROWS': [5,1,4,6,3]
		'id FETCH FIRST 0 ROWS ONLY': []int{}
		'id OFFSET 10 ROWS FETCH FIRST 2 ROWS ONLY': []int{}
		'id DESC FETCH FIRST 9223372036854775807 ROWS ONLY': [7,6,5,4,3,2,1]
		'id OFFSET 9223372036854775807 ROWS FETCH FIRST 2 ROWS ONLY': []int{}
	} {
		mut rows := sql.query(base + clause)!
		mut ids := []int{}
		for row in rows {
			ids << row.get_int('ID')!
		}
		assert ids == expected, clause
	}
	mut prepared := sql.prepare(base + 'score DESC NULLS LAST, id DESC OFFSET :skip_count ROWS FETCH FIRST :take_count ROWS ONLY')!
	for skip, expected in [[5,6], [6,4], [4,1], [1,3], [3,7], [7,2], [2], []int{}] {
		mut cursor := prepared.query_cursor({
			'skip_count': vsql.new_integer_value(skip)
			'take_count': vsql.new_integer_value(2)
		})!
		mut ids := []int{}
		for {
			row, found := cursor.next()!
			if !found { break }
			ids << row.get_int('ID')!
		}
		assert ids == expected
	}
}

fn test_incomplete_nullable_index_never_drops_rows_from_order_by() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-sparse-order-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('readings', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('score', .i64_, true)!,
	], ['id'])!
	index := storage.SchemaIndexDef.new('by_score', 'score')!
	spec := storage.TypedTableSpec.new(table, [index])!
	db.register_table(spec)!
	session := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for id in 1 .. 4 {
		mut row := storage.TypedRowData.new()
		row.set('id', i64(id))
		if id != 2 { row.set('score', i64(id)) }
		writes.put('readings', id.str().bytes(), row)
	}
	session.apply_write_set(mut db, writes, storage.ChunkConfig.default(), storage.CommitMeta{})!
	assert session.equality_index_ready(mut db, spec, index)!
	assert !db.sql_index_covers_all_rows(spec, index, db.checkout('main')!.cid)!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer { sql.close() }
	for staged in [false,true] {
		if staged { sql.query('BEGIN')! }
		mut rows := sql.query('SELECT id FROM readings ORDER BY score ASC NULLS FIRST')!
		mut ids := []int{}
		for row in rows { ids << row.get_int('ID')! }
		assert ids == [2,1,3]
		if staged { sql.query('ROLLBACK')! }
	}
}

@[heap]
struct TableScanProbe {
	PollyBackend
mut:
	selected []string
}

fn (mut probe TableScanProbe) open_scan(table vsql.Table, request vsql.ScanRequest) !vsql.ScanCursor {
	cursor := probe.PollyBackend.open_scan(table, request)!
	if cursor is PollyScanCursor {
		probe.selected = cursor.columns.clone()
	}
	return cursor
}

fn test_table_projection_handles_historical_slots_and_hidden_sort_keys() ! {
	root := os.join_path(os.temp_dir(), 'sql-table-projection-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut setup := create_database(root, CreateOptions{})!
	setup.query_script("
		CREATE TABLE samples (id BIGINT PRIMARY KEY, score BIGINT, title VARCHAR(100));
		INSERT INTO samples VALUES (1,3,'one'),(2,8,'two'),(3,5,'three');
		ALTER TABLE samples RENAME COLUMN title TO label;
		ALTER TABLE samples ADD COLUMN status BIGINT DEFAULT 7;
	")!
	setup.close()
	mut probe := &TableScanProbe{ PollyBackend: open_repository_backend(root, 'main', 'main', '', false)! }
	mut sql := vsql.open_backend('POLLYDB', probe)!
	defer { sql.close() }
	probe.PollyBackend.connection = sql
	for staged in [false, true] {
		if staged {
			sql.query('BEGIN')!
			sql.query("UPDATE samples SET label='changed', status=9 WHERE id=2")!
		}
		mut rows := sql.query('SELECT label FROM samples FETCH FIRST 1 ROW ONLY')!
		assert (rows.next() or { panic('missing first row') }).get_string('LABEL')! == 'one'
		assert probe.selected == ['LABEL']
		rows = sql.query('SELECT label FROM samples WHERE status>=7 ORDER BY score DESC FETCH FIRST 1 ROW ONLY')!
		assert (rows.next() or { panic('missing ordered row') }).get_string('LABEL')! == if staged { 'changed' } else { 'two' }
		assert probe.selected == ['SCORE', 'LABEL', 'STATUS']
		rows = sql.query('SELECT status FROM samples WHERE id=1')!
		assert (rows.next() or { panic('missing historical value') }).get_int('STATUS')! == 7
		assert probe.selected == ['ID','STATUS']
		rows = sql.query('SELECT * FROM samples WHERE id=2')!
		assert (rows.next() or { panic('missing full row') }).get_int('STATUS')! == if staged { 9 } else { 7 }
		assert probe.selected.len == 0
		if staged { sql.query('ROLLBACK')! }
	}
}
