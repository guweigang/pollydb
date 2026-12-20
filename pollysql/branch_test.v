module pollysql

import os
import pollyhub
import storage
import time
import vsql

fn branch_test_repository(root string) !&vsql.Connection {
	mut database := storage.PersistentDatabase.init(root, 'main')!
	database.close()!
	mut conn := open(root, 'main', 'main')!
	conn.query('CREATE TABLE items (id INTEGER PRIMARY KEY, name VARCHAR(30))')!
	conn.query("INSERT INTO items VALUES (1, 'base')")!
	return conn
}

fn preview_branch_merge(mut conn vsql.Connection) !vsql.Row {
	mut stmt, count := conn.prepare_pg('SELECT * FROM POLLY_MERGE_PREVIEW($1, $2)')!
	assert count == 2
	types := stmt.infer_pg_parameter_types([
		vsql.new_null_value(.is_varchar),
		vsql.new_null_value(.is_varchar),
	], [true, true])!
	assert types.len == 2
	assert types[0] == .is_varchar
	assert types[1] == .is_varchar
	params := vsql.pg_parameters([vsql.new_varchar_value('main'), vsql.new_varchar_value('review')])
	mut result := stmt.query(params)!
	return result.next() or { error('missing merge preview') }
}

fn merge_previewed_branches(mut conn vsql.Connection, preview vsql.Row) ! {
	mut stmt, count := conn.prepare_pg('MERGE BRANCH review INTO main EXPECT SOURCE $1 TARGET $2')!
	assert count == 2
	parameters := [preview.get('SOURCE_COMMIT')!, preview.get('TARGET_COMMIT')!]
	stmt.query(vsql.pg_parameters(parameters))!
}

fn assert_branch_sql_error(mut conn vsql.Connection, statement string, state string) ! {
	conn.query(statement) or {
		assert err.code() == vsql.sqlstate_to_int(state), err.msg()
		return
	}
	return error('expected SQLSTATE ${state}')
}

fn test_sql_merge_uses_previewed_heads_and_records_both_parents() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-branches-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut main := branch_test_repository(root)!
	defer { main.close() }
	main.query('ALTER TABLE items ADD COLUMN score BIGINT')!
	main.query('CREATE INDEX items_score ON items(score)')!
	main.query('CREATE BRANCH review FROM main')!
	mut source := open(root, 'main', 'review')!
	defer { source.close() }
	source.query("INSERT INTO items VALUES (2, 'review', 20)")!
	main.query("INSERT INTO items VALUES (3, 'main', 30)")!

	mut branches := main.query('SELECT branch_name, head_commit FROM POLLY_BRANCHES() WHERE is_current = TRUE')!
	current := branches.next() or { return error('missing current branch') }
	assert current.get_string('BRANCH_NAME')! == 'main'
	assert branches.next() == none

	mut preview := preview_branch_merge(mut main)!
	assert preview.get_int('CONFLICT_COUNT')! == 0
	main.query('BEGIN')!
	merge_previewed_branches(mut main, preview)!
	source.query("INSERT INTO items VALUES (4, 'advanced source', 40)")!
	assert_branch_sql_error(mut main, 'COMMIT', '40001')!
	main.query('ROLLBACK')!
	assert preview_branch_merge(mut main)!.get_string('TARGET_COMMIT')! == preview.get_string('TARGET_COMMIT')!

	preview = preview_branch_merge(mut main)!
	mut other := open(root, 'main', 'main')!
	defer { other.close() }
	other.query("INSERT INTO items VALUES (5, 'advanced target', 50)")!
	mut stale_target := false
	merge_previewed_branches(mut main, preview) or {
		assert err.code() == vsql.sqlstate_to_int('40001'), err.msg()
		stale_target = true
	}
	assert stale_target
	preview = preview_branch_merge(mut main)!

	main.query('BEGIN')!
	merge_previewed_branches(mut main, preview)!
	main.query('ROLLBACK')!
	assert preview_branch_merge(mut main)!.get_string('TARGET_COMMIT')! == preview.get_string('TARGET_COMMIT')!

	merge_previewed_branches(mut main, preview)!
	mut rows := main.query('SELECT id FROM items ORDER BY id')!
	for id in 1 .. 6 {
		row := rows.next() or { return error('missing merged row') }
		assert row.get_int('ID')! == id
	}
	assert rows.next() == none
	mut indexed := main.query('SELECT id FROM items WHERE score = 40')!
	indexed_row := indexed.next() or { return error('missing merged row in secondary index') }
	assert indexed_row.get_int('ID')! == 4

	mut database := storage.open_database(root, 'main')!
	defer { database.close_without_checkpoint() }
	commit := database.checkout('main')!
	assert commit.virtual_roots.any(it.name.starts_with('sql_index_ready:') && it.fresh)
	assert commit.parent_cids == [preview.get_string('TARGET_COMMIT')!,
		preview.get_string('SOURCE_COMMIT')!]
	assert database.branch('review')!.commit_cid == preview.get_string('SOURCE_COMMIT')!
}

fn test_sql_branch_changes_reject_conflicts_and_mixed_writes() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-branch-conflicts-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut main := branch_test_repository(root)!
	defer { main.close() }
	main.query('BEGIN')!
	main.query('CREATE BRANCH discarded FROM main')!
	main.query('ROLLBACK')!
	mut discarded := main.query("SELECT branch_name FROM POLLY_BRANCHES() WHERE branch_name = 'discarded'")!
	assert discarded.next() == none
	main.query('BEGIN')!
	main.query('CREATE BRANCH discarded FROM main')!
	assert_branch_sql_error(mut main, "INSERT INTO items VALUES (2, 'staged')", '25001')!
	main.query('ROLLBACK')!
	mut rows := main.query('SELECT id FROM items WHERE id = 2')!
	assert rows.next() == none
	main.query('CREATE BRANCH review FROM main')!
	assert_branch_sql_error(mut main, 'CREATE BRANCH review FROM main', '42710')!
	assert_branch_sql_error(mut main, 'MERGE BRANCH review INTO main', '42601')!

	mut source := open(root, 'main', 'review')!
	defer { source.close() }
	main.query("UPDATE items SET name = 'main' WHERE id = 1")!
	source.query("UPDATE items SET name = 'review' WHERE id = 1")!
	preview := preview_branch_merge(mut main)!
	assert preview.get_int('CONFLICT_COUNT')! > 0
	mut conflict := false
	merge_previewed_branches(mut main, preview) or {
		assert err.code() == vsql.sqlstate_to_int('23000'), err.msg()
		conflict = true
	}
	assert conflict
	assert preview_branch_merge(mut main)!.get_string('TARGET_COMMIT')! == preview.get_string('TARGET_COMMIT')!
	pollyhub.init_governance(root, 'owner', 'test-token')!
	assert_branch_sql_error(mut main, 'CREATE BRANCH guarded FROM main', '42501')!
}

fn test_sql_branch_statements_require_pollytree() ! {
	mut database := storage.MemoryDatabase.new('main')!
	mut conn := open_memory(mut database, 'main')!
	defer { conn.close() }
	assert_branch_sql_error(mut conn, 'CREATE BRANCH review FROM main', '0A000')!
	assert_branch_sql_error(mut conn, 'SELECT * FROM POLLY_BRANCHES()', '0A000')!
}

fn test_sql_create_branch_with_an_empty_source() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-empty-branch-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut database := storage.PersistentDatabase.init(root, 'main')!
	database.close()!
	mut conn := open(root, 'main', 'main')!
	defer { conn.close() }
	conn.query('CREATE BRANCH "feature/report" FROM main')!
	mut result := conn.query("SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name = 'feature/report'")!
	row := result.next() or { return error('missing branch from empty source') }
	assert row.get_null('HEAD_COMMIT')!
	conn.query('CREATE TABLE ids (id INTEGER PRIMARY KEY)')!
	base := sql_branch_head(mut conn, 'main')!
	conn.query('ALTER BRANCH "feature/report" RESET TO COMMIT \'${base}\' EXPECT NULL')!
	assert sql_branch_head(mut conn, 'feature/report')! == base
}

fn sql_branch_head(mut conn vsql.Connection, branch string) !string {
	mut statement := conn.prepare('SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name = :name')!
	mut result := statement.query({
		'NAME': vsql.new_varchar_value(branch)
	})!
	if row := result.next() {
		return row.get_string('HEAD_COMMIT')!
	}
	return error('unknown branch: ${branch}')
}

fn test_sql_branch_lifecycle_from_one_session() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-branch-lifecycle-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut conn := branch_test_repository(root)!
	defer { conn.close() }
	base := sql_branch_head(mut conn, 'main')!
	conn.query("INSERT INTO items VALUES (2, 'main')")!
	query := 'SELECT id FROM items ORDER BY id'
	mut main_rows := conn.query(query)!
	assert (main_rows.next() or { return error('missing first main row') }).get_int('ID')! == 1
	assert (main_rows.next() or { return error('missing second main row') }).get_int('ID')! == 2
	conn.query("CREATE BRANCH review FROM COMMIT '${base}'")!
	conn.query('SWITCH BRANCH review')!
	mut rows := conn.query(query)!
	assert (rows.next() or { return error('missing historical row') }).get_int('ID')! == 1
	assert rows.next() == none

	conn.query("INSERT INTO items VALUES (3, 'review')")!
	review := sql_branch_head(mut conn, 'review')!
	conn.query('BEGIN')!
	conn.query('ALTER BRANCH review RENAME TO "feature/review"')!
	conn.query('ROLLBACK')!
	assert sql_branch_head(mut conn, 'review')! == review
	conn.query('ALTER BRANCH review RENAME TO "feature/review"')!
	assert_branch_sql_error(mut conn, 'SWITCH BRANCH review', '42704')!
	rows = conn.query('SELECT branch_name FROM POLLY_BRANCHES() WHERE is_current = TRUE')!
	assert (rows.next() or { return error('missing renamed current branch') }).get_string('BRANCH_NAME')! == 'feature/review'

	assert_branch_sql_error(mut conn, 'ALTER BRANCH "feature/review" RESET TO COMMIT \'${base}\' EXPECT \'${base}\'', '40001')!
	conn.query('ALTER BRANCH "feature/review" RESET TO COMMIT \'${base}\' EXPECT \'${review}\'')!
	assert sql_branch_head(mut conn, 'feature/review')! == base
	assert_branch_sql_error(mut conn, 'DROP BRANCH "feature/review"', '55000')!
	conn.query('BEGIN')!
	assert_branch_sql_error(mut conn, 'SWITCH BRANCH main', '25001')!
	conn.query('ROLLBACK')!
	conn.query('SWITCH BRANCH main')!
	conn.query('DROP BRANCH "feature/review"')!
	assert_branch_sql_error(mut conn, 'SWITCH BRANCH "feature/review"', '42704')!
	assert_branch_sql_error(mut conn, 'ALTER BRANCH main RENAME TO other', '55000')!

	mut repository := storage.open_database(root, 'main')!
	repository.close()!
	rows = conn.query('SELECT branch_name FROM POLLY_BRANCHES()')!
	assert (rows.next() or { return error('missing main branch') }).get_string('BRANCH_NAME')! == 'main'
	assert rows.next() == none
}

fn test_sql_merge_conflict_details_and_resolution() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-branch-resolution-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut conn := branch_test_repository(root)!
	defer { conn.close() }
	conn.query('CREATE BRANCH review FROM main')!
	conn.query("UPDATE items SET name = 'target value' WHERE id = 1")!
	conn.query('SWITCH BRANCH review')!
	conn.query("UPDATE items SET name = 'source value' WHERE id = 1")!
	conn.query("INSERT INTO items VALUES (2, 'nonconflicting source row')")!
	conn.query('SWITCH BRANCH main')!
	target := sql_branch_head(mut conn, 'main')!
	source := sql_branch_head(mut conn, 'review')!
	mut rows := conn.query("SELECT * FROM POLLY_MERGE_CONFLICTS('main', 'review')")!
	conflict := rows.next() or { return error('missing SQL merge conflict') }
	assert conflict.get_string('TARGET_COMMIT')! == target
	assert conflict.get_string('SOURCE_COMMIT')! == source
	assert conflict.get_string('TARGET_ROW')!.contains('target value')
	assert conflict.get_string('SOURCE_ROW')!.contains('source value')
	assert rows.next() == none

	conn.query("MERGE BRANCH review INTO main EXPECT SOURCE '${source}' TARGET '${target}' ON CONFLICT USE TARGET")!
	rows = conn.query('SELECT name FROM items ORDER BY id')!
	assert (rows.next() or { return error('missing resolved row') }).get_string('NAME')! == 'target value'
	assert (rows.next() or { return error('missing nonconflicting row') }).get_string('NAME')! == 'nonconflicting source row'
}

fn test_sql_repository_commit_workflow() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-repository-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut conn := branch_test_repository(root)!
	defer { conn.close() }
	base := sql_branch_head(mut conn, 'main')!
	conn.query('BEGIN')!
	conn.query("INSERT INTO items VALUES (2, 'new')")!
	mut commit, count := conn.prepare_pg('COMMIT MESSAGE $1')!
	assert count == 1
	commit.query(vsql.pg_parameters([vsql.new_varchar_value('add the second row')]))!
	first := sql_branch_head(mut conn, 'main')!
	mut result := conn.query("SELECT message FROM POLLY_COMMIT('${first}')")!
	assert (result.next() or { return error('missing commit') }).get_string('MESSAGE')! == 'add the second row'

	conn.query("AMEND COMMIT EXPECT '${first}' MESSAGE 'corrected message'")!
	amended := sql_branch_head(mut conn, 'main')!
	assert amended != first
	result = conn.query("SELECT parent_cids FROM POLLY_COMMIT('${amended}')")!
	assert (result.next() or { return error('missing amended commit') }).get_string('PARENT_CIDS')! == '["${base}"]'
	assert_branch_sql_error(mut conn, "AMEND COMMIT EXPECT '${first}' MESSAGE 'stale'", '40001')!
	conn.query("CREATE TAG release_1 FROM COMMIT '${amended}'")!
	conn.query("REVERT COMMIT '${amended}' EXPECT '${amended}'")!
	reverted := sql_branch_head(mut conn, 'main')!
	result = conn.query('SELECT id FROM items WHERE id = 2')!
	assert result.next() == none
	conn.query("CHERRY PICK COMMIT '${amended}' EXPECT '${reverted}'")!
	result = conn.query('SELECT id FROM items WHERE id = 2')!
	assert (result.next() or { return error('missing cherry-picked row') }).get_int('ID')! == 2

	conn.query('CREATE BRANCH review FROM TAG release_1')!
	assert sql_branch_head(mut conn, 'review')! == amended
	conn.query('BEGIN')!
	conn.query('DROP TAG release_1')!
	conn.query('ROLLBACK')!
	result = conn.query("SELECT commit_cid FROM POLLY_TAGS() WHERE tag_name = 'release_1'")!
	assert (result.next() or { return error('missing tag') }).get_string('COMMIT_CID')! == amended
	conn.query('DROP TAG release_1')!
	result = conn.query('SELECT * FROM POLLY_TAGS()')!
	assert result.next() == none
	conn.query("CREATE REMOTE origin TO URL 'http://127.0.0.1:9999'")!
	result = conn.query('SELECT location FROM POLLY_REMOTES()')!
	assert (result.next() or { return error('missing configured remote') }).get_string('LOCATION')! == 'http://127.0.0.1:9999'
	assert_branch_sql_error(mut conn, "CREATE REMOTE forbidden TO URL 'https://user:password@example.invalid'", '22023')!
	conn.query('DROP REMOTE origin')!
	conn.query('CHECKPOINT REPOSITORY DATA ONLY')!
	conn.query('REFRESH REPOSITORY INDEXES')!
	conn.query('REBUILD REPOSITORY INDEXES')!
	conn.query('CHECKPOINT REPOSITORY FULL')!
	result = conn.query('SELECT table_count FROM POLLY_REPOSITORY_STATUS()')!
	assert (result.next() or { return error('missing repository status') }).get_int('TABLE_COUNT')! == 1
}

fn test_sql_rebase_linear_branch_checks_both_heads() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-rebase-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut conn := branch_test_repository(root)!
	defer { conn.close() }
	conn.query('CREATE BRANCH review FROM main')!
	conn.query("INSERT INTO items VALUES (2, 'main')")!
	conn.query('SWITCH BRANCH review')!
	conn.query("INSERT INTO items VALUES (3, 'review')")!
	conn.query("INSERT INTO items VALUES (4, 'review again')")!
	old_review := sql_branch_head(mut conn, 'review')!
	main := sql_branch_head(mut conn, 'main')!
	conn.query("REBASE BRANCH review ONTO main EXPECT SOURCE '${old_review}' TARGET '${main}'")!
	assert sql_branch_head(mut conn, 'review')! != old_review
	assert sql_branch_head(mut conn, 'main')! == main
	assert_branch_sql_error(mut conn, "REBASE BRANCH review ONTO main EXPECT SOURCE '${old_review}' TARGET '${main}'", '40001')!
	mut result := conn.query('SELECT id FROM items ORDER BY id')!
	for id in 1 .. 5 {
		assert (result.next() or { return error('missing rebased row') }).get_int('ID')! == id
	}
}

fn test_sql_repository_sync_preserves_catalog_and_rejects_divergence() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-sync-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	source_root := os.join_path(root, 'source')
	target_root := os.join_path(root, 'target')
	mut source := branch_test_repository(source_root)!
	defer { source.close() }
	mut target_db := storage.PersistentDatabase.init(target_root, 'main')!
	target_db.close()!
	mut sender := storage.PersistentRepository.open_default(source_root, 'main')!
	defer { sender.close_without_checkpoint() }
	mut receiver := storage.PersistentRepository.open_default(target_root, 'main')!
	defer { receiver.close_without_checkpoint() }
	storage.sync_branch_fast_forward(mut sender, 'main', mut receiver, 'main')!
	mut target := open(target_root, 'main', 'main')!
	defer { target.close() }
	mut result := target.query('SELECT name FROM items')!
	assert (result.next() or { return error('missing synchronized SQL row') }).get_string('NAME')! == 'base'

	source.query("INSERT INTO items VALUES (2, 'source only')")!
	target.query("INSERT INTO items VALUES (3, 'target only')")!
	target_head := sql_branch_head(mut target, 'main')!
	sender.close_without_checkpoint()
	receiver.close_without_checkpoint()
	sender = storage.PersistentRepository.open_default(source_root, 'main')!
	receiver = storage.PersistentRepository.open_default(target_root, 'main')!
	mut rejected := false
	storage.sync_branch_fast_forward(mut sender, 'main', mut receiver, 'main') or {
		assert err.code() == 40001
		rejected = true
	}
	assert rejected
	assert sql_branch_head(mut target, 'main')! == target_head
}

fn test_sql_merge_per_key() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-choices-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut conn := branch_test_repository(root)!
	defer { conn.close() }
	conn.query("INSERT INTO items VALUES (2, 'base')")!
	conn.query('CREATE BRANCH review FROM main')!
	conn.query("UPDATE items SET name = 'target'")!
	conn.query('SWITCH BRANCH review')!
	conn.query("UPDATE items SET name = 'source'")!
	conn.query('SWITCH BRANCH main')!
	preview := preview_branch_merge(mut conn)!
	mut conflicts := conn.query("SELECT * FROM POLLY_MERGE_CONFLICTS('main','review') ORDER BY row_key_hex")!
	first := (conflicts.next() or { return error('first') }).get_string('ROW_KEY_HEX')!
	second := (conflicts.next() or { return error('second') }).get_string('ROW_KEY_HEX')!
	mut stmt, count := conn.prepare_pg('MERGE BRANCH review INTO main EXPECT SOURCE $1 TARGET $2 ON CONFLICT USE PER_KEY $3')!
	assert count == 3
	for value in ['${first}:SOURCE', '${first}:TARGET,${first}:SOURCE', '${first}:TARGET,dead:SOURCE', '${second}:SOURCE,${first}:TARGET'] {
		stmt.query(vsql.pg_parameters([preview.get('SOURCE_COMMIT')!, preview.get('TARGET_COMMIT')!,vsql.new_varchar_value(value)])) or {
			assert !value.starts_with(second + ':')
			assert sql_branch_head(mut conn,'main')! == preview.get_string('TARGET_COMMIT')!
			continue
		}
		assert value.starts_with(second + ':')
	}
	mut rows := conn.query('SELECT name FROM items ORDER BY id')!
	assert (rows.next() or {return error('row1')}).get_string('NAME')! == 'target'
	assert (rows.next() or {return error('row2')}).get_string('NAME')! == 'source'
}
