module main

import os
import pollymeta
import rand
import vsql

fn test_pollyd_options_select_the_database_and_listener() ! {
	defaults := parse_daemon_options([]string{})!
	assert defaults.engine == .pollytree
	assert defaults.discover_from_meta
	assert defaults.database == ''
	assert defaults.http_addr == '127.0.0.1:19191'
	assert defaults.pg_port == 5432

	options := parse_daemon_options(['--engine', 'file', 'app.pollydb', '--pg-port', '15432'])!
	assert options.engine == .file
	assert options.database == os.abs_path('app.pollydb')
	assert options.http_addr == ''
	assert options.pg_port == 15432

	repository := parse_daemon_options(['.', 'release', '127.0.0.1:19192'])!
	assert repository.branch == 'release'
	assert repository.http_addr == '127.0.0.1:19192'

	for args in [['--pg-port', 'bad'], ['--pg-port', '65536'], ['--engine', 'file'],
		['--engine', 'memory', 'unexpected']] {
		parse_daemon_options(args) or { continue }
		assert false, 'accepted invalid daemon options: ${args}'
	}
}

fn test_pollyd_toml_and_cli_merge_values_and_named_mounts() ! {
	dir := os.join_path(os.temp_dir(), 'pollyd-config-${rand.uuid_v4()}')
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'pollyd.toml')
	os.write_file(path, '
pg_port = 15432
http_addr = "127.0.0.1:19199"
trust_local = true
[s3]
uri = "s3://polly-test/production"
region = "ap-southeast-1"
databases = ["orders"]
cache_dir = "cache"
')!
	config := parse_daemon_options(['--config', path])!
	assert config.pg_port == 15432
	assert config.http_addr == '127.0.0.1:19199'
	assert config.trust_local
	assert config.s3.selects('orders')
	assert !config.s3.selects('archive')
	assert config.s3.cache_dir == os.join_path(dir, 'cache')
	assert config.discover_from_meta && config.databases.len == 0

	override := parse_daemon_options(['--pg-port', '0', '--s3-databases', '*', '--config', path,
		'--db', 'scratch=memory', '--s3-cache-dir', './local-cache'])!
	assert override.pg_port == 0
	assert override.s3.selector == ['*']
	assert override.s3.region == 'ap-southeast-1'
	assert override.s3.cache_dir == os.abs_path('./local-cache')
	assert override.databases.len == 1
	assert override.databases[0].name == 'scratch'
}

fn test_pollyd_cli_s3_selector_validates_against_named_engines() ! {
	s3_args := ['--s3-uri', 's3://polly-test/production', '--s3-region', 'ap-southeast-1',
		'--s3-cache-dir', 'local-cache', '--s3-databases']
	mut args := s3_args.clone()
	args << ['orders, inventory', '--db', 'orders=pollytree', '--db', 'scratch=memory']
	options := parse_daemon_options(args)!
	assert options.s3.selector == ['orders', 'inventory']
	for selector in ['orders,*', 'orders,orders', 'orders,', 'scratch'] {
		mut invalid := s3_args.clone()
		invalid << [selector, '--db', 'scratch=memory']
		parse_daemon_options(invalid) or { continue }
		assert false, 'accepted invalid S3 selector ${selector}'
	}
}

fn test_pollyd_memory_connections_share_one_database() ! {
	options := parse_daemon_options(['--engine', 'memory'])!
	connections := sql_connections(options, 'main')!
	mut first := connections()!
	first.query_script('CREATE TABLE items (id BIGINT PRIMARY KEY); INSERT INTO items VALUES (7);')!
	first.close()

	mut second := connections()!
	defer {
		second.close()
	}
	mut rows := second.query('SELECT id FROM items')!
	assert (rows.next() or { panic('missing committed row') }).get_int('ID')! == 7
}

fn test_pollyd_mounts_named_databases_without_sharing_memory_state_between_names() ! {
	options := parse_daemon_options(['--db', 'first=memory', '--db', 'second=memory', '--pg-port',
		'15432', '--http-addr', '127.0.0.1:19000'])!
	assert options.pg_port == 15432
	assert options.http_addr == '127.0.0.1:19000'

	mounts := mount_named_databases(options.databases, none)!
	assert mounts.router.names == ['first', 'second']
	mut first := mounts.router.open_database('first')!
	defer {
		first.close()
	}
	mut second := mounts.router.open_database('second')!
	defer {
		second.close()
	}
	first.query_script('CREATE TABLE items (id BIGINT PRIMARY KEY); INSERT INTO items VALUES (7);')!
	second.query_script('CREATE TABLE items (id BIGINT PRIMARY KEY); INSERT INTO items VALUES (9);')!
	mut first_rows := first.query('SELECT id FROM items')!
	assert (first_rows.next() or { panic('missing first database row') }).get_int('ID')! == 7
	mut second_rows := second.query('SELECT id FROM items')!
	assert (second_rows.next() or { panic('missing second database row') }).get_int('ID')! == 9

	mounts.router.open_database('missing') or {
		assert err.msg().contains('database "missing" does not exist')
		return
	}
	panic('unknown name opened a database')
}

fn test_pollyd_rejects_invalid_and_ambiguous_database_mounts() ! {
	for args in [
		['--db', 'cache=memory', '--db', 'cache=memory'],
		['--db', 'cache=memory', '--engine', 'memory'],
		['--db', 'cache=memory', 'unexpected'],
		['--db', 'bad/name=memory'],
		['--db', 'repo=pollytree'],
		['--db', 'file=file:'],
		['--db', 'cache=memory:extra'],
	] {
		parse_daemon_options(args) or { continue }
		assert false, 'accepted invalid daemon options: ${args}'
	}
	options := parse_daemon_options(['--db', 'archive=file:folder.db', '--db', 'docs=pollytree:.'])!
	assert options.databases[0].location == os.abs_path('folder.db')
	assert options.databases[1].location == os.abs_path('.')
}

fn test_create_database_registers_live_memory_and_durable_storage() ! {
	root := os.join_path(os.temp_dir(), 'pollyd-create-${rand.uuid_v4()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut registry := pollymeta.Registry{ root: root }
	mut guard := registry.lock_daemon()!
	defer {
		registry.unlock_daemon(mut guard)
	}
	mut catalog := new_daemon_catalog(registry)!
	bootstrap := catalog.open_session('postgres')!
	mut admin := bootstrap.connection
	defer {
		admin.close()
	}
	admin.query('CREATE DATABASE scratch ENGINE memory')!
	admin.query("CREATE DATABASE archive WITH ENGINE = 'FILE'")!
	assert catalog.database_names()! == ['archive', 'postgres', 'scratch']

	entries := registry.databases()!
	assert entries.any(it.name == 'scratch' && it.connection_name == 'scratch' && it.engine == 'memory')
	assert entries.any(it.name == 'archive' && it.engine == 'file' && os.is_file(it.location))
	assert registry.connectable_databases()!.keys() == ['archive']

	session := catalog.open_session('scratch')!
	mut first := session.connection
	first.query_script('CREATE TABLE sample (id BIGINT PRIMARY KEY); INSERT INTO sample VALUES (1)')!
	first.close()
	next := catalog.open_session('scratch')!
	mut second := next.connection
	defer {
		second.close()
	}
	mut rows := second.query('SELECT id FROM sample')!
	assert (rows.next() or { panic('missing memory row') }).get_int('ID')! == 1

	mut duplicate := false
	admin.query('CREATE DATABASE scratch ENGINE file') or {
		assert err.code() == vsql.sqlstate_to_int('42P04')
		duplicate = true
		vsql.Result{}
	}
	assert duplicate

	admin.query('BEGIN')!
	mut blocked := false
	admin.query('CREATE DATABASE blocked ENGINE memory') or {
		assert err.code() == vsql.sqlstate_to_int('25001')
		blocked = true
		vsql.Result{}
	}
	assert blocked
	admin.query('ROLLBACK')!
	assert 'blocked' !in catalog.database_names()!
}

fn test_toml_mounts_are_rejected_even_with_cli_overrides() ! {
	path := os.join_path(os.temp_dir(), 'pollyd-mounts-${rand.uuid_v4()}.toml')
	defer { os.rm(path) or {} }
	os.write_file(path, '[[databases]]\nname="old"\nengine="memory"\n')!
	for args in [['--config',path], ['--config',path,'--db','new=memory']] {
		parse_daemon_options(args) or {
			assert err.msg().contains('pollyd attach')
			continue
		}
		assert false, 'unexpected TOML mount'
	}
}

fn test_debug_memory_diagnostics_and_worker_bounds() {
	init_gc_tuning()
	payload := collect_memory_diagnostics(true)
	assert payload.contains('"heap_bytes"')
	assert payload.contains('"unmapped_bytes"')
	assert payload.contains('"active_sessions"')
	assert payload.contains('"sql_check_entries"')
	assert http_worker_count() >= 1 && http_worker_count() <= 32
	assert s3_api_worker_count() >= 1 && s3_api_worker_count() <= 32
}
