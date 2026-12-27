module storage

import os
import time

fn cursor_run(dir string, reuse bool) ![]string {
	defer { os.rmdir_all(dir) or {} }
	table := TableDef.new('events', [
		ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('message', .string_, false)!,
	], ['id'])!
	mut initial := PersistentDatabase.init(dir, 'main')!
	initial.register_table(TypedTableSpec.new(table, [SchemaIndexDef.new('message', 'message')!])!)!
	initial.close()!
	mut cursor := WriteCursor{}
	mut roots := []string{}
	for batch in 0 .. 6 {
		mut db := PersistentDatabase.open_with_journal(dir, 'main')!
		session := db.open_session('main')!
		mut writes := TypedWriteSet.new()
		count := if batch == 0 { 320 } else { 2 }
		for i in 0 .. count {
			id := '${i}-${batch}'
			mut row := TypedRowData.new()
			row.set('id', id)
			row.set('message', 'message-${id}')
			writes.put('events', id.bytes(), row)
		}
		cfg := ChunkConfig.default().with_write_diff(false)
		meta := CommitMeta{author: 'test', message: 'append', timestamp: i64(batch + 1)}
		// Simulate a separate writer advancing the head between two batches.
		if reuse && batch != 2 {
			_ = cursor.apply(session, mut db, writes, cfg, meta)!
			assert cursor.tree.nodes.len > 1
		} else {
			_ = session.apply_write_set(mut db, writes, cfg, meta)!
		}
		roots << db.engine.checkout('main')!.root_cid
		db.close_without_checkpoint()
	}
	mut db := PersistentDatabase.open_with_journal(dir, 'main')!
	defer { db.close_without_checkpoint() }
	session := db.open_session('main')!
	assert session.scan_table(mut db, 'events', 0)!.len == 330
	return roots
}

fn test_incremental_cursor_matches_cold_reopen_and_follows_external_commit() ! {
	dir := os.join_path(os.vtmp_dir(), 'polly-cursor-${os.getpid()}-${time.utc().unix_nano()}')
	expected := cursor_run(dir + '-cold', false)!
	assert cursor_run(dir + '-warm', true)! == expected
}

fn test_append_proof_and_published_read_follow_their_own_revision() ! {
	dir := os.join_path(os.vtmp_dir(), 'polly-append-${os.getpid()}-${time.utc().unix_nano()}')
	defer { os.rmdir_all(dir) or {} }
	table := TableDef.new('events', [ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('message', .string_, false)!], ['id'])!
	mut initial := PersistentDatabase.init(dir, 'main')!
	initial.register_table(TypedTableSpec.new(table, [])!)!
	initial.close()!
	mut cursor := WriteCursor{}
	cfg := ChunkConfig.default().with_small_patch_limit(512)
	for batch in 0 .. 3 {
		mut db := PersistentDatabase.open_with_journal(dir, 'main')!
		session := db.open_session('main')!
		if batch == 1 {
			$if linux || darwin {
				assert cursor.publication or { return error("missing publication") } == db.node_publication() or { return error("missing current publication") }
			}
		}
		mut writes := TypedWriteSet.new()
		for i in 0 .. 256 {
			key := '${batch}-${i}'
			mut row := TypedRowData.new()
			row.set('id', key)
			row.set('message', 'entry')
			writes.put('events', key.bytes(), row)
		}
		if batch == 2 {
			for value in ['first', 'last'] {
				mut row := TypedRowData.new()
				row.set('id', '0-0')
				row.set('message', value)
				writes.put('events', '0-0'.bytes(), row)
			}
		}
		head := cursor.apply(session, mut db, writes, cfg, CommitMeta{timestamp: i64(batch+1)})!
		if batch == 1 {
			db.checkpoint()!
			$if linux || darwin {
				assert cursor.publication or { return error("missing publication") } != db.node_publication() or { return error("missing current publication") }
			}
			_ = db.create_branch('other', head.commit_cid)!
		}
		db.close_without_checkpoint()
		mut reader := PersistentDatabase.open_catalog_snapshot(dir, 'main')!
		first := reader.begin_published_read('main')!
		second := reader.begin_published_read('main')!
		assert first.count_rows('events')! == (batch + 1) * 256
		assert second.count_rows('events')! == (batch + 1) * 256
		if batch == 2 {
			assert second.get_row('events', '0-0'.bytes())!.data.get('message')! as string == 'last'
			other := reader.begin_published_read('other')!
			assert other.count_rows('events')! == 512
			assert second.count_rows('events')! == 768
		}
		reader.close_without_checkpoint()
	}
}
