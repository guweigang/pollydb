module pollysql

import os
import storage
import time
import vsql

fn test_sql_writes_share_branch_with_native_storage() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('items', [
		storage.ColumnDef.new('id', .i64_, false)!,
		storage.ColumnDef.new('name', .string_, true)!,
	], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [storage.SchemaIndexDef.new('id_idx', 'id')!])!)!
	session := db.open_session('main')!
	mut original := storage.TypedRowData.new()
	original.set('id', i64(1))
	original.set('name', 'native')
	session.put_row(mut db, 'items', 'legacy-id'.bytes(), original, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'native row' })!
	db.close()!

	mut first := open(root, 'main', 'main')!
	defer {
		first.close()
	}
	mut other := open(root, 'main', 'main')!
	defer {
		other.close()
	}
	first.query("UPDATE items SET name = 'sql' WHERE id = 1")!
	mut prepared := other.prepare('SELECT name FROM items WHERE id = :id')!
	mut query := prepared.query({
		'id': vsql.new_bigint_value(1)
	})!
	assert (query.next() or { panic('missing SQL row') }).get_string('NAME')! == 'sql'

	first.query('BEGIN')!
	first.query('DELETE FROM items WHERE id = 1')!
	query = first.query('SELECT * FROM items')!
	assert query.next() == none
	first.query('ROLLBACK')!

	first.query('START TRANSACTION ISOLATION LEVEL SERIALIZABLE')!
	first.query("INSERT INTO items (id, name) VALUES (2, 'first')")!
	other.query("INSERT INTO items (id, name) VALUES (3, 'other')")!
	first.query('COMMIT') or {
		assert err.msg().contains('40001')
		first.query('ROLLBACK')!
	}
	query = other.query('SELECT id FROM items ORDER BY id')!
	assert (query.next() or { panic('missing legacy row') }).get_int('ID')! == 1
	assert (query.next() or { panic('missing concurrent row') }).get_int('ID')! == 3
	assert query.next() == none

	mut duplicate_rejected := false
	first.query("INSERT INTO items (id, name) VALUES (1, 'duplicate')") or {
		duplicate_rejected = err.msg().contains('23505')
	}
	assert duplicate_rejected

	first.query('START TRANSACTION')!
	first.query('DELETE FROM items WHERE id = 3')!
	first.query('COMMIT')!
	mut reopened := storage.open_database(root, 'main')!
	defer {
		reopened.close_without_checkpoint()
	}
	native := reopened.open_session('main')!
	assert native.get_row(mut reopened, 'items', 'legacy-id'.bytes())!.data.get('name')! == storage.ColumnValue('sql')
	assert native.scan_table(mut reopened, 'items', 0)!.len == 1

	first.query('BEGIN ISOLATION LEVEL SERIALIZABLE')!
	first.query("INSERT INTO items VALUES (4, 'staged')")!
	mut from_native := storage.TypedRowData.new()
	from_native.set('id', i64(5))
	from_native.set('name', 'native commit')
	native.put_row(mut reopened, 'items', '5'.bytes(), from_native, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'advance branch from native storage' })!
	mut conflict := false
	first.query('COMMIT') or {
		conflict = err.code() == 40001
	}
	assert conflict
	first.query('ROLLBACK')!
	query = other.query('SELECT id FROM items ORDER BY id')!
	assert (query.next() or { panic('missing legacy row') }).get_int('ID')! == 1
	assert (query.next() or { panic('missing native commit') }).get_int('ID')! == 5
	assert query.next() == none
}

fn test_sql_create_table_and_insert() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut connection := open(root, 'main', 'main')!
	defer {
		connection.close()
	}
	mut results := connection.query_script("CREATE TABLE notes (id BIGINT, body VARCHAR(100), PRIMARY KEY (id)); INSERT INTO notes (id, body) VALUES (1, 'a;b'), (2, 'it''s second'); /* separator ; */ SELECT body FROM notes ORDER BY id;")!
	assert results.len == 3
	assert (results[2].next() or { panic('missing note') }).get_string('BODY')! == 'a;b'
	assert (results[2].next() or { panic('missing second note') }).get_string('BODY')! == "it's second"

	mut rejected := false
	connection.query("INSERT INTO notes VALUES (3, 'unstaged'), (2, 'duplicate')") or {
		rejected = err.msg().contains('23505')
	}
	assert rejected
	mut rows := connection.query('SELECT * FROM notes WHERE id = 3')!
	assert rows.next() == none

	connection.query('BEGIN')!
	connection.query("INSERT INTO notes VALUES (3, 'pending')")!
	connection.close()
	rows = connection.query('SELECT * FROM notes WHERE id = 3')!
	assert rows.next() == none
}

fn test_sql_and_native_conflicting_commits_publish_only_one_head() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-publish-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	table := storage.TableDef.new('items', [storage.ColumnDef.new('id', .i64_, false)!], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [])!)!
	db.close()!

	mut sql_conn := open(root, 'main', 'main')!
	defer {
		sql_conn.close()
	}
	sql_conn.query('BEGIN ISOLATION LEVEL SERIALIZABLE')!
	sql_conn.query('INSERT INTO items VALUES (1)')!

	ready := chan bool{cap: 1}
	publish := chan bool{cap: 1}
	native := spawn fn [root, ready, publish] () int {
		mut native_db := storage.open_database(root, 'main') or { panic(err) }
		defer {
			// A stale native checkpoint must also preserve the winner's head.
			native_db.close() or { panic(err) }
		}
		session := native_db.open_session('main') or { panic(err) }
		mut tx := session.begin_working_set(mut native_db) or { panic(err) }
		mut row := storage.TypedRowData.new()
		row.set('id', i64(2))
		tx.put_row('items', '2'.bytes(), row, storage.ChunkConfig.default()) or { panic(err) }
		ready <- true
		_ = <-publish
		tx.commit(mut native_db, storage.CommitMeta{ message: 'native race' }) or {
			return err.code()
		}
		return 0
	}()
	_ = <-ready
	publish <- true
	mut sql_code := 0
	sql_conn.query('COMMIT') or {
		sql_code = err.code()
		sql_conn.query('ROLLBACK')!
	}
	native_code := native.wait()
	assert (sql_code == 0 && native_code == 40001) || (sql_code == 40001 && native_code == 0)

	mut rows := sql_conn.query('SELECT id FROM items')!
	winner := if sql_code == 0 { 1 } else { 2 }
	assert (rows.next() or { panic('committed row missing') }).get_int('ID')! == winner
	assert rows.next() == none
}

fn test_create_table_with_rows_commits_or_rolls_back_as_one_change() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-ddl-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut connection := open(root, 'main', 'main')!
	defer {
		connection.close()
	}
	mut observer := open(root, 'main', 'main')!
	defer {
		observer.close()
	}

	connection.query('BEGIN')!
	connection.query('CREATE TABLE notes (id VARCHAR(100), body VARCHAR(100), PRIMARY KEY (id))')!
	connection.query("INSERT INTO notes VALUES ('one', 'visible here')")!
	mut local := connection.query('SELECT body FROM notes')!
	assert (local.next() or { panic('missing transaction row') }).get_string('BODY')! == 'visible here'

	mut hidden := false
	observer.query('SELECT body FROM notes') or { hidden = err.msg().contains('no such table') }
	assert hidden
	connection.query('COMMIT')!

	mut reopened := storage.open_database(root, 'main')!
	native := reopened.open_session('main')!
	assert 'NOTES' in native.table_names()
	row := native.get_row(mut reopened, 'NOTES', 'one'.bytes())!
	assert row.data.get('BODY')! == storage.ColumnValue('visible here')
	reopened.close_without_checkpoint()

	connection.query('BEGIN')!
	connection.query('CREATE TABLE discarded (id BIGINT, PRIMARY KEY (id))')!
	connection.query('INSERT INTO discarded VALUES (1)')!
	connection.query('ROLLBACK')!
	mut discarded := false
	observer.query('SELECT * FROM discarded') or { discarded = err.msg().contains('no such table') }
	assert discarded

	connection.query('BEGIN')!
	connection.query('CREATE TABLE empty_notes (id BIGINT, PRIMARY KEY (id))')!
	connection.query('COMMIT')!
	mut empty := observer.query('SELECT * FROM empty_notes')!
	assert empty.next() == none
}

fn test_sql_column_widths_survive_reopen_and_apply_to_native_writes() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-widths-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!

	mut writer := open(root, 'main', 'main')!
	writer.query('CREATE TABLE limits (id BIGINT, small SMALLINT, medium INTEGER, tag CHAR(3), label VARCHAR(2), PRIMARY KEY (id))')!
	writer.query("INSERT INTO limits VALUES (1, -32768, 2147483647, '中', '雪😀')")!
	writer.close()

	mut reader := open(root, 'main', 'main')!
	defer {
		reader.close()
	}
	mut result := reader.query('SELECT small, medium, tag, label FROM limits')!
	assert result.columns[0].typ.typ == .is_smallint
	assert result.columns[1].typ.typ == .is_integer
	assert result.columns[2].typ.typ == .is_character
	assert result.columns[2].typ.size == 3
	assert result.columns[3].typ.typ == .is_varchar
	assert result.columns[3].typ.size == 2
	row := result.next() or { panic('missing typed row') }
	assert row.get_int('SMALL')! == -32768
	assert row.get_int('MEDIUM')! == 2147483647
	assert row.get_string('TAG')! == '中  '
	assert row.get_string('LABEL')! == '雪😀'

	mut too_wide := false
	reader.query("UPDATE limits SET label = '雪😀山' WHERE id = 1") or {
		too_wide = err.code() == vsql.sqlstate_to_int('22001')
	}
	assert too_wide
	mut too_large := false
	reader.query('UPDATE limits SET small = 32768 WHERE id = 1') or {
		too_large = err.code() == vsql.sqlstate_to_int('22003')
	}
	assert too_large

	mut native := storage.open_database(root, 'main')!
	defer {
		native.close_without_checkpoint()
	}
	session := native.open_session('main')!
	spec := session.table_spec('LIMITS')!
	assert spec.table.column('SMALL')!.integer_bits == 16
	assert spec.table.column('MEDIUM')!.integer_bits == 32

	mut native_row := storage.TypedRowData.new()
	native_row.set('ID', i64(2))
	native_row.set('SMALL', i64(1))
	native_row.set('MEDIUM', i64(2147483648))
	native_row.set('TAG', '中  ')
	native_row.set('LABEL', '雪😀')
	mut native_integer_rejected := false
	session.put_row(mut native, 'LIMITS', '2'.bytes(), native_row, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'test native column constraints' }) or {
		native_integer_rejected = err.code() == 22003
	}
	assert native_integer_rejected
	native_row.set('MEDIUM', i64(0))
	native_row.set('TAG', '中')
	mut native_char_rejected := false
	session.put_row(mut native, 'LIMITS', '2'.bytes(), native_row, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'test fixed width' }) or {
		native_char_rejected = err.code() == 22001
	}
	assert native_char_rejected
	mut unchanged := reader.query('SELECT id FROM limits ORDER BY id')!
	assert (unchanged.next() or { panic('missing original row') }).get_int('ID')! == 1
	assert unchanged.next() == none

	native.register_or_update_table(storage.TypedTableSpec.new(spec.table,
		[storage.SchemaIndexDef.new('small_index', 'SMALL')!])!)!
	native.rebuild_indexes_at_branch('main', ['LIMITS'], storage.ChunkConfig.default())!
	mut outside_range := reader.query('SELECT id FROM limits WHERE small = 32768')!
	assert outside_range.next() == none
}

fn test_sql_drop_table_is_transactional_and_isolates_reused_names() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-drop-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	def := storage.TableDef.new('items', [storage.ColumnDef.new('id', .i64_, false)!], ['id'])!
	spec := storage.TypedTableSpec.new(def, [storage.SchemaIndexDef.new('by_id', 'id')!])!
	db.register_table(spec)!
	native := db.open_session('main')!
	mut old_row := storage.TypedRowData.new()
	old_row.set('id', i64(1))
	original := native.put_row(mut db, 'items', 'old'.bytes(), old_row, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'legacy items' })!.update.snapshot.commit.cid
	db.close()!

	mut first := open(root, 'main', 'main')!
	defer {
		first.close()
	}
	mut other := open(root, 'main', 'main')!
	defer {
		other.close()
	}
	first.query('BEGIN')!
	first.query('DROP TABLE items')!
	mut hidden := false
	first.query('SELECT id FROM items') or {
		hidden = err.code() == vsql.sqlstate_to_int('42P01')
	}
	assert hidden
	mut visible := other.query('SELECT id FROM items')!
	assert (visible.next() or { panic('missing committed row') }).get_int('ID')! == 1
	first.query('ROLLBACK')!
	visible = first.query('SELECT id FROM items')!
	assert (visible.next() or { panic('missing restored row') }).get_int('ID')! == 1

	first.query('BEGIN')!
	first.query('DROP TABLE items')!
	first.query('CREATE TABLE items (id BIGINT, note VARCHAR(30), PRIMARY KEY (id))')!
	mut empty := first.query('SELECT * FROM items')!
	assert empty.next() == none
	first.query("INSERT INTO items VALUES (1, 'recreated')")!
	first.query('COMMIT')!
	visible = other.query('SELECT note FROM items WHERE id = 1')!
	assert (visible.next() or { panic('missing replacement row') }).get_string('NOTE')! == 'recreated'

	db = storage.open_database(root, 'main')!
	db.create_branch('history', original)!
	db.close()!
	mut historical := open(root, 'main', 'history')!
	defer {
		historical.close()
	}
	empty = historical.query('SELECT * FROM items')!
	assert empty.next() == none

	mut stale_db := storage.open_database(root, 'main')!
	defer {
		stale_db.close_without_checkpoint()
	}
	stale := stale_db.open_session('main')!
	assert 'ITEMS' in stale.table_names(), '${stale.table_names()}'
	cfg := storage.ChunkConfig.default()
	meta := storage.CommitMeta{ message: 'write through retired catalog' }
	mut stale_row := storage.TypedRowData.new()
	stale_row.set('ID', i64(2))
	stale_row.set('NOTE', 'stale')
	mut group := stale_db.begin_default_high_throughput_group_commit_session()!
	mut split_group := stale_db.begin_split_group_commit_session(storage.SessionOptions.for_branch('main'), storage.GroupCommitOptions.high_throughput(),
		cfg)!
	group.put_row(mut stale_db, 'ITEMS', 'stale'.bytes(), stale_row, cfg, meta)!
	split_group.put_row(mut stale_db, 'ITEMS', 'stale'.bytes(), stale_row, cfg, meta)!
	first.query('BEGIN')!
	first.query("INSERT INTO items VALUES (2, 'catalog conflict')")!
	historical.query('DROP TABLE items')!
	mut conflicted := false
	first.query('COMMIT') or {
		conflicted = err.code() == 40001
	}
	assert conflicted
	first.query('ROLLBACK')!
	for writer_cfg in [cfg, cfg.with_split_backed_working_set(true)] {
		mut native_conflict := false
		stale.put_row(mut stale_db, 'ITEMS', 'stale'.bytes(), stale_row, writer_cfg, meta) or {
			assert err.code() == 40001, err.msg()
			native_conflict = true
		}
		assert native_conflict
	}
	mut group_conflict := false
	group.flush(mut stale_db) or {
		assert err.code() == 40001, err.msg()
		group_conflict = true
	}
	assert group_conflict
	mut split_group_conflict := false
	split_group.flush(mut stale_db) or {
		assert err.code() == 40001, err.msg()
		split_group_conflict = true
	}
	assert split_group_conflict
	mut dropped := false
	other.query('SELECT * FROM items') or {
		dropped = err.code() == vsql.sqlstate_to_int('42P01')
	}
	assert dropped
	db = storage.open_database(root, 'main')!
	defer {
		db.close_without_checkpoint()
	}
	db.register_table(spec)!
	current := db.open_session('history')!
	assert current.scan_table(mut db, 'items', 0)!.len == 0
	assert current.lookup_index(mut db, 'items', 'by_id', i64(1), 0)!.len == 0
	current.put_row(mut db, 'items', 'new'.bytes(), old_row, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'recreated through native storage' })!
	found := current.lookup_index(mut db, 'items', 'by_id', i64(1), 0)!
	assert found.len == 1
	assert found[0].primary_key == 'new'.bytes()
}

fn test_sql_ddl_preserves_other_tables_in_split_backed_branches() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-split-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	for name in ['items', 'kept'] {
		def := storage.TableDef.new(name, [storage.ColumnDef.new('id', .i64_, false)!], ['id'])!
		db.register_table(storage.TypedTableSpec.new(def, [])!)!
	}
	mut row := storage.TypedRowData.new()
	row.set('id', i64(7))
	mut writes := storage.TypedWriteSet.new()
	writes.put('items', '7'.bytes(), row)
	writes.put('kept', '7'.bytes(), row)
	split := db.apply_typed_write_set_split_backed('main', writes, storage.ChunkConfig.default(),
		storage.CommitMeta{ message: 'split-backed rows' })!.update.snapshot.commit.cid
	db.create_branch('history', split)!
	db.close()!

	mut first := open(root, 'main', 'main')!
	defer {
		first.close()
	}
	first.query('BEGIN')!
	first.query('DROP TABLE items')!
	first.query('CREATE TABLE items (id BIGINT, PRIMARY KEY (id))')!
	first.query('INSERT INTO items VALUES (8)')!
	first.query('COMMIT')!
	mut current := first.query('SELECT id FROM kept')!
	assert (current.next() or { panic('missing unrelated main row') }).get_int('ID')! == 7

	mut historical := open(root, 'main', 'history')!
	defer {
		historical.close()
	}
	mut empty := historical.query('SELECT id FROM items')!
	assert empty.next() == none
	current = historical.query('SELECT id FROM kept')!
	assert (current.next() or { panic('missing unrelated historical row') }).get_int('ID')! == 7
}

fn test_sql_schemas_are_transactional_and_isolate_qualified_names() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-schema-${os.getpid()}-${time.now().unix_nano()}')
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

	mut unknown_catalog := false
	first.query('CREATE SCHEMA missing.sales') or {
		assert err.code() == vsql.sqlstate_to_int('3D000'), err.msg()
		unknown_catalog = true
	}
	assert unknown_catalog

	first.query('BEGIN')!
	first.query('CREATE SCHEMA pollydb.sales')!
	first.query('CREATE TABLE sales.items (id BIGINT, PRIMARY KEY (id))')!
	first.query('INSERT INTO sales.items VALUES (1)')!
	assert first.catalog().schemas()!.map(it.name) == ['PUBLIC', 'SALES']
	assert other.catalog().schemas()!.map(it.name) == ['PUBLIC']
	first.query('ROLLBACK')!
	assert first.catalog().schemas()!.map(it.name) == ['PUBLIC']

	first.query('BEGIN')!
	first.query('CREATE SCHEMA sales')!
	first.query('CREATE SCHEMA support')!
	first.query('CREATE TABLE sales.items (id BIGINT, PRIMARY KEY (id))')!
	first.query('CREATE TABLE support.items (id BIGINT, PRIMARY KEY (id))')!
	first.query('INSERT INTO sales.items VALUES (10)')!
	first.query('INSERT INTO support.items VALUES (20)')!
	first.query('COMMIT')!
	first.close()

	other.query("SET SCHEMA 'SALES'")!
	mut rows := other.query('SELECT id FROM items')!
	assert (rows.next() or { panic('missing sales item') }).get_int('ID')! == 10
	rows = other.query('SELECT id FROM support.items')!
	assert (rows.next() or { panic('missing support item') }).get_int('ID')! == 20
	assert other.catalog().schema_tables('SALES')!.len == 1

	mut restricted := false
	other.query('DROP SCHEMA sales RESTRICT') or {
		assert err.code() == vsql.sqlstate_to_int('2BP01'), err.msg()
		restricted = true
	}
	assert restricted
	other.query('BEGIN')!
	other.query('DROP SCHEMA sales CASCADE')!
	assert other.catalog().schemas()!.map(it.name) == ['PUBLIC', 'SUPPORT']
	other.query('ROLLBACK')!
	rows = other.query('SELECT id FROM sales.items')!
	assert (rows.next() or { panic('missing restored sales item') }).get_int('ID')! == 10

	other.query('DROP SCHEMA sales CASCADE')!
	assert other.catalog().schemas()!.map(it.name) == ['PUBLIC', 'SUPPORT']
	other.query('CREATE SCHEMA sales')!
	other.query('CREATE TABLE sales.items (id BIGINT, PRIMARY KEY (id))')!
	rows = other.query('SELECT id FROM sales.items')!
	assert rows.next() == none
	rows = other.query('SELECT id FROM support.items')!
	assert (rows.next() or { panic('missing support item after cascade') }).get_int('ID')! == 20
}

fn test_sql_preserves_quoted_schema_table_and_column_names() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-quoted-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut first := open(root, 'main', 'main')!
	defer {
		first.close()
	}
	first.query('CREATE SCHEMA "a.b"')!
	first.query('CREATE SCHEMA "a"')!
	first.query('CREATE TABLE "a.b"."c" ("key" BIGINT, PRIMARY KEY ("key"))')!
	first.query('CREATE TABLE "a"."b.c" ("key" BIGINT, PRIMARY KEY ("key"))')!
	first.query('INSERT INTO "a.b"."c" VALUES (1)')!
	first.query('INSERT INTO "a"."b.c" VALUES (2)')!
	mut rows := first.query('SELECT "key" FROM "a.b"."c"')!
	assert (rows.next() or { panic('missing quoted row') }).get_int('key')! == 1
	rows = first.query('SELECT "key" FROM "a"."b.c"')!
	assert (rows.next() or { panic('missing second quoted row') }).get_int('key')! == 2
}

fn test_sql_drop_schema_cascade_checks_all_native_dependencies_before_mutating() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-schema-dependency-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut connection := open(root, 'main', 'main')!
	defer {
		connection.close()
	}
	connection.query('CREATE SCHEMA reporting')!
	connection.query('CREATE TABLE reporting.a_free (id BIGINT, PRIMARY KEY (id))')!
	connection.query('CREATE TABLE reporting.z_protected (id BIGINT, PRIMARY KEY (id))')!
	connection.query('INSERT INTO reporting.a_free VALUES (1)')!

	db = storage.open_database(root, 'main')!
	db.register_aggregate_projection(storage.AggregateProjectionDef.sum_i64('report-total',
		'REPORTING.Z_PROTECTED', 'ID')!)!
	db.close()!
	mut rejected := false
	connection.query('DROP SCHEMA reporting CASCADE') or {
		assert err.code() == vsql.sqlstate_to_int('2BP01'), err.msg()
		rejected = true
	}
	assert rejected
	assert connection.catalog().schema_tables('REPORTING')!.len == 2
	mut rows := connection.query('SELECT id FROM reporting.a_free')!
	assert (rows.next() or { panic('cascade removed an unrelated row') }).get_int('ID')! == 1
}
