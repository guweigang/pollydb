module pollymeta

import os
import rand

fn test_meta_connection_names_skip_missing_databases_and_preserve_identity_on_collision() ! {
	root := os.join_path(os.temp_dir(), 'polly-meta-discovery-${rand.uuid_v4()}')
	defer {
		os.rmdir_all(root) or {}
	}
	first_dir := os.join_path(root, 'first')
	second_dir := os.join_path(root, 'second')
	repo := os.join_path(root, 'projects')
	os.mkdir_all(first_dir)!
	os.mkdir_all(second_dir)!
	os.mkdir_all(os.join_path(repo, '.pollydb'))!
	os.write_file(os.join_path(repo, '.pollydb', 'repo.meta'), '')!
	first_path := os.join_path(first_dir, 'archive.pollydb')
	second_path := os.join_path(second_dir, 'archive.pollydb')
	os.write_file(first_path, '')!
	os.write_file(second_path, '')!
	registry := Registry{ root: os.join_path(root, 'meta') }
	first := registry.register('file', first_path, '', true)!
	_ = registry.register('pollytree', repo, 'main', true)!
	_ = registry.register('memory', '', 'main', true)!
	_ = registry.register('file', os.join_path(root, 'missing.pollydb'), '', true)!
	mut names := registry.connectable_databases()!
	assert names.keys().sorted() == ['archive', 'projects']
	assert names['archive'].id == first.id

	second := registry.register('file', second_path, '', true)!
	names = registry.connectable_databases()!
	assert 'archive' !in names
	assert names[stable_database_name(first)].id == first.id
	assert names[stable_database_name(second)].id == second.id

	os.rm(first_path)!
	names = registry.connectable_databases()!
	assert stable_database_name(first) !in names
	assert 'archive' !in names
	assert names[stable_database_name(second)].id == second.id
}

fn test_connection_security_rechecks_managed_identity_on_a_warm_snapshot() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'polly-meta-connection-${rand.uuid_v4()}')
	defer { os.rmdir_all(root) or {} }
	registry := Registry{ root: root, security_cache: &SecurityCache{} }
	repo := os.join_path(root, 'managed', 'fixture', 'orders')
	meta := os.join_path(repo, '.pollydb', 'repo.meta')
	os.mkdir_all(os.dir(meta))!
	os.write_file(meta, '')!
	_ = registry.register('pollytree', repo, 'main', true)!
	entry := registry.connectable_databases()!['orders'] or { return error('missing fixture') }
	assert registry.is_managed_database(entry)
	_ = registry.connection_security(entry)!
	// No Meta commit, but the underlying store is no longer present.
	os.rm(meta)!
	if _ := registry.connection_security(entry) {
		assert false
	}
	os.write_file(meta, '')!
	_ = registry.connection_security(entry)!
	registry.change_managed(entry, 'rename', 'renamed', 'test')!
	renamed := registry.connectable_databases()!['renamed'] or { return error('rename failed') }
	_ = registry.connection_security(renamed)!
	registry.change_managed(renamed, 'archive', '', 'test')!
	if _ := registry.connection_security(renamed) {
		assert false
	}
	if _ := registry.connection_security(entry) {
		assert false
	}
}
