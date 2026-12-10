module pollymeta

import os
import pollysql
import storage
import time

fn test_registry_reopens_and_imports_native_branch_commits_once() ! {
	root := os.join_path(os.temp_dir(), 'polly-meta-test-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	registry := Registry{ root: os.join_path(root, 'meta') }
	path := os.join_path(root, 'user')
	mut connection := pollysql.create_database(path, pollysql.CreateOptions{})!
	connection.query_script('CREATE TABLE values_table (id BIGINT PRIMARY KEY); INSERT INTO values_table VALUES(1);')!
	connection.close()

	entry := registry.register('pollytree', path, 'main', true)!
	assert registry.register('pollytree', path, 'main', false)!.id == entry.id
	initial := registry.history(entry.id)!
	assert initial.len == 3
	assert initial.map(it.operation) == ['create', 'commit', 'commit']
	assert initial[2].parent_cid == initial[1].commit_cid

	mut db := storage.open_database(path, 'main')!
	head := db.checkout('main')!
	db.create_branch('other', head.cid)!
	mut row := storage.TypedRowData.new()
	row.set('ID', i64(2))
	mut write := storage.TypedWriteSet.new()
	write.put('VALUES_TABLE', '2'.bytes(), row)
	db.apply_typed_write_set('other', write, storage.ChunkConfig.default(), storage.CommitMeta{
		author:  'native'
		message: 'tracked without SQL'
	})!
	db.close()!

	history := registry.history(entry.id)!
	assert history.any(it.branch == 'other' && it.message == 'tracked without SQL')
	assert registry.history(entry.id)!.map(it.id) == history.map(it.id)
	assert registry.databases()!.len == 1
}

fn test_registry_records_memory_lifecycle_and_committed_counts() ! {
	root := os.join_path(os.temp_dir(), 'polly-meta-memory-test-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	registry := Registry{ root: root }
	entry := registry.register('memory', '', 'main', true)!
	registry.finish_sql(entry, 'main', 2)!
	assert registry.databases()![0].state == 'closed'
	changes := registry.history(entry.id)!
	assert changes.filter(it.operation == 'sql_commit')[0].write_count == 2
	assert changes.any(it.operation == 'close')
}
