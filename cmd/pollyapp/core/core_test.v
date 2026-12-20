module core

import net.http
import os
import rand
import time

fn test_config_roundtrip_and_next_port() {
	tmp := os.join_path(os.temp_dir(), 'pollyapp_core_test_${rand.uuid_v4()}')
	os.mkdir_all(tmp) or { panic(err) }
	defer {
		os.rmdir_all(tmp) or {}
	}
	path := os.join_path(tmp, 'pollyapp.json')

	// Missing file returns default config with a free port.
	mut cfg := load_config(path) or { panic(err) }
	assert cfg.instances.len == 1
	assert cfg.instances[0].pg_port >= 5432
	assert cfg.selected_id == cfg.instances[0].id

	// Add second instance and verify it chooses a distinct free port.
	second := new_instance_template(cfg.instances)
	assert second.pg_port > cfg.instances[0].pg_port
	cfg.instances << second
	cfg.selected_id = second.id

	save_config(path, cfg) or { panic(err) }
	loaded := load_config(path) or { panic(err) }
	assert loaded.instances.len == 2
	assert loaded.selected_id == second.id
	assert loaded.instances[1].pg_port == second.pg_port
}

fn test_build_pollyd_args_and_bootstrap_detection() {
	inst_local := InstanceConfig{
		id:                 'a'
		name:               'Local'
		pg_port:            5432
		github_api_enabled: true
		http_addr:          '127.0.0.1:19191'
		trust_local:        true
	}
	assert build_pollyd_args(inst_local) == ['--pg-port', '5432', '--http-addr', '127.0.0.1:19191',
		'--trust-local']

	inst_no_http := InstanceConfig{
		id:                 'b'
		name:               'Auth'
		pg_port:            5435
		github_api_enabled: false
		http_addr:          '127.0.0.1:19195'
		trust_local:        false
	}
	assert build_pollyd_args(inst_no_http) == ['--pg-port', '5435', '--http-addr', 'off']

	inst_s3 := InstanceConfig{
		id:                 'c'
		name:               'S3Node'
		pg_port:            5436
		github_api_enabled: true
		http_addr:          '127.0.0.1:19196'
		s3_api_enabled:     true
		s3_api_addr:        '127.0.0.1:19006'
		s3_api_region:      'us-east-1'
		s3_api_access_key:  'pollykey'
		s3_api_secret_key:  'secret_xyz'
		db_user:            'admin'
		trust_local:        false
	}
	validate_instance_config(inst_s3) or { panic(err) }
	launch := build_pollyd_launch(inst_s3)
	assert launch.managed_config_path.ends_with('pollyd.managed.toml')
	assert launch.managed_config_toml.contains('[s3_api]')
	assert launch.managed_config_toml.contains('addr = "127.0.0.1:19006"')
	assert launch.managed_config_toml.contains('[blob_store]\nbackend = "local"')
	assert launch.extra_env['POLLY_S3_API_SECRET'] == 'secret_xyz'
	assert launch.args.contains('--config')

	// Remote S3 blob_store generates [blob_store] + [[databases]] mounts.
	inst_blob_s3 := InstanceConfig{
		...inst_s3
		blob_store_backend:  's3'
		blob_store_uri:      's3://remote-blobs/polly'
		blob_store_endpoint: 'http://127.0.0.1:9000'
		blob_store_region:   'us-east-1'
	}
	validate_instance_config(inst_blob_s3) or { panic(err) }
	blob_launch := build_pollyd_launch_with_dbs(inst_blob_s3, [
		DatabaseInfo{
			connection_name: 'crm'
			engine:          'pollytree'
			location:        '/tmp/crm'
		},
	])
	assert blob_launch.managed_config_toml.contains('backend = "s3"')
	assert blob_launch.managed_config_toml.contains('uri = "s3://remote-blobs/polly"')
	assert blob_launch.managed_config_toml.contains('endpoint = "http://127.0.0.1:9000"')
	assert blob_launch.managed_config_toml.contains('[[databases]]')
	assert blob_launch.managed_config_toml.contains('name = "crm"')

	assert detect_needs_bootstrap('pollyd: initialize PollyHub first with pollyd auth-bootstrap USER')
	assert !detect_needs_bootstrap('PostgreSQL listen failed on 127.0.0.1:5432')
}

fn test_parse_meta_databases_json() {
	sample := '[
		{"id":"aaa","connection_name":"zeta","engine":"pollytree","location":"/tmp/zeta","default_branch":"main","state":"open","is_system":false},
		{"id":"bbb","connection_name":"alpha","engine":"file","location":"/tmp/alpha.pollydb","default_branch":"","state":"open","is_system":false},
		{"id":"ccc","connection_name":"archived_db","engine":"pollytree","location":"/tmp/old","default_branch":"main","state":"archived","is_system":false}
	]'
	dbs := parse_meta_databases_json(sample) or { panic(err) }
	assert dbs.len == 3
	assert dbs[0].connection_name == 'alpha'
	assert dbs[1].connection_name == 'zeta'
	assert dbs[2].connection_name == 'postgres'
	assert dbs[2].is_system

	empty_dbs := parse_meta_databases_json('[]') or { panic(err) }
	assert empty_dbs.len == 1
	assert empty_dbs[0].connection_name == 'postgres'
}

fn test_merge_toml_mounted_databases() {
	tmp := os.join_path(os.temp_dir(), 'pollyapp_toml_mount_${rand.uuid_v4()}')
	db_dir := os.join_path(tmp, 'studio-data')
	os.mkdir_all(db_dir) or { panic(err) }
	defer {
		os.rmdir_all(tmp) or {}
	}
	cfg_file := os.join_path(tmp, 'studio-s3.toml')
	os.write_file(cfg_file, 'pg_port = 15474\n\n[[databases]]\nname = "studio"\nengine = "pollytree"\npath = "${db_dir}"\n') or {
		panic(err)
	}
	inst := InstanceConfig{
		id:          'studio'
		config_path: cfg_file
	}
	meta_dbs := [
		DatabaseInfo{
			id:              'meta-123'
			connection_name: 'studio-data'
			engine:          'pollytree'
			location:        db_dir
			default_branch:  'main'
			state:           'open'
		},
	]
	merged := merge_toml_mounted_databases(inst, meta_dbs)
	assert merged.len == 2
	assert merged[0].connection_name == 'studio'
	assert merged[0].id == 'meta-123'
	assert merged[0].default_branch == 'main'
	assert merged[1].connection_name == 'postgres'
	assert merged[1].is_system
}

fn test_psql_command_and_uri_generation() {
	inst_local := InstanceConfig{
		pg_port:     5432
		trust_local: true
	}
	cmd1 := build_psql_command('/usr/local/bin/psql', inst_local, 'agentcrm')
	assert cmd1 == "'/usr/local/bin/psql' -h 127.0.0.1 -p 5432 -d 'agentcrm'"
	assert build_connection_uri(inst_local, 'agentcrm') == 'postgresql://127.0.0.1:5432/agentcrm'

	inst_auth := InstanceConfig{
		pg_port:     5440
		trust_local: false
		db_user:     'admin'
	}
	cmd2 := build_psql_command('', inst_auth, 'app_db')
	assert cmd2 == "psql -h 127.0.0.1 -p 5440 -d 'app_db' -U 'admin'"
	assert build_connection_uri(inst_auth, 'app_db') == 'postgresql://admin@127.0.0.1:5440/app_db'
}

fn test_resolve_new_database_path_and_validation() {
	inst := InstanceConfig{
		id:       'dev'
		data_dir: '/tmp/polly_test_data'
	}
	assert resolve_new_database_path(inst, 'crm', 'pollytree', '') == os.join_path('/tmp/polly_test_data',
		'crm')
	assert resolve_new_database_path(inst, 'notes', 'file', '') == os.join_path('/tmp/polly_test_data',
		'notes.pollydb')
	assert valid_db_name('ads_crm-01')
	assert !valid_db_name('')
	assert !valid_db_name('bad name!')
}

fn test_parse_lsof_port_owner_and_pollyd_detection() {
	pg_out := 'p901\ncpostgres\nf7\n'
	pg_owner := parse_lsof_port_owner(pg_out)
	assert pg_owner.pid == 901
	assert pg_owner.command == 'postgres'
	assert !is_pollyd_process(pg_owner)

	polly_out := 'p4242\ncpollyd\n'
	polly_owner := parse_lsof_port_owner(polly_out)
	assert polly_owner.pid == 4242
	assert polly_owner.command == 'pollyd'
	assert is_pollyd_process(polly_owner)
}

fn test_windows_netstat_tasklist_and_psql_command() {
	netstat_sample := '
Active Connections

  Proto  Local Address          Foreign Address        State           PID
  TCP    0.0.0.0:135            0.0.0.0:0              LISTENING       1120
  TCP    127.0.0.1:5432         0.0.0.0:0              LISTENING       4812
  TCP    127.0.0.1:54320        0.0.0.0:0              LISTENING       9999
  TCP    [::1]:5433             [::]:0                 LISTENING       7788
'
	assert parse_windows_netstat_pid(netstat_sample, 5432) == 4812
	assert parse_windows_netstat_pid(netstat_sample, 5433) == 7788
	assert parse_windows_netstat_pid(netstat_sample, 5434) == 0

	tasklist_pg := '"postgres.exe","4812","Services","0","24,108 K"\r\n'
	assert parse_windows_tasklist_name(tasklist_pg) == 'postgres.exe'
	assert !is_pollyd_process(PortOwner{ command: 'postgres.exe', pid: 4812 })

	tasklist_polly := '"pollyd.exe","7788","Console","1","18,040 K"\r\n'
	assert parse_windows_tasklist_name(tasklist_polly) == 'pollyd.exe'
	assert is_pollyd_process(PortOwner{ command: 'pollyd.exe', pid: 7788 })

	inst := InstanceConfig{
		pg_port:     5433
		trust_local: false
		db_user:     'admin'
	}
	win_cmd := build_windows_psql_command(r'C:\Program Files\PostgreSQL\17\bin\psql.exe',
		inst, 'agentcrm')
	assert win_cmd == r'"C:\Program Files\PostgreSQL\17\bin\psql.exe" -h 127.0.0.1 -p 5433 -d agentcrm -U admin'
}

fn test_semver_compare_and_update_feed_parsing() {
	assert compare_semver('0.1.0', '0.1.0') == 0
	assert compare_semver('0.1.0', 'v0.1.1') == -1
	assert compare_semver('0.2.0', '0.1.9') == 1
	assert compare_semver('0.1.0-beta.1', '0.1.0') == -1
	assert compare_semver('0.1.0', '0.1.0-beta.1') == 1

	feed_newer := '{"version":"0.2.0","url":"https://pollydb.com/download","notes":"New features"}'
	res1 := parse_update_feed_json(feed_newer, '0.1.0') or { panic(err) }
	assert res1.state == .available
	assert res1.latest_version == '0.2.0'
	assert res1.download_url == 'https://pollydb.com/download'
	assert res1.release_notes == 'New features'

	gh_same := '{"tag_name":"v0.1.0","html_url":"https://github.com/guweigang/pollydb/releases/tag/v0.1.0","body":"Initial"}'
	res2 := parse_github_release_json(gh_same, '0.1.0') or { panic(err) }
	assert res2.state == .up_to_date
	assert res2.latest_version == '0.1.0'

	assert parse_pollyd_version_output('pollyd 0.1.0\n') == '0.1.0'
	assert parse_pollyd_version_output('pollyd v0.2.3\r\n') == '0.2.3'
	assert parse_pollyd_version_output('0.1.0') == '0.1.0'
	assert parse_pollyd_version_output('pollyd: unknown option') == ''
}

fn test_e2e_polly_and_pollyd_lifecycle() {
	polly_bin := os.join_path(@VMODROOT, 'build', 'polly')
	pollyd_bin := os.join_path(@VMODROOT, 'build', 'pollyd')
	if !os.is_file(polly_bin) || !os.is_file(pollyd_bin) {
		return
	}
	assert detect_pollyd_version(pollyd_bin) == app_version

	tmp := os.join_path(os.temp_dir(), 'pollyapp_e2e_${rand.uuid_v4()}')
	meta_dir := os.join_path(tmp, 'meta')
	data_dir := os.join_path(tmp, 'data')
	os.mkdir_all(meta_dir) or { panic(err) }
	os.mkdir_all(data_dir) or { panic(err) }
	defer {
		os.rmdir_all(tmp) or {}
	}

	port := 15900 + int(rand.u32n(800) or { 42 })
	http_port := 25900 + int(rand.u32n(800) or { 42 })
	mut inst := InstanceConfig{
		id:          'e2e_${port}'
		name:        'E2E Test'
		pg_port:     port
		http_addr:   '127.0.0.1:${http_port}'
		meta_dir:    meta_dir
		data_dir:    data_dir
		trust_local: false
	}

	// 1. Create pollytree and file databases and verify Meta discovery.
	tree_path := create_database(polly_bin, inst, 'demo_tree', 'pollytree', '') or { panic(err) }
	create_database(polly_bin, inst, 'demo_file', 'file', '') or { panic(err) }
	dbs := list_databases(polly_bin, inst) or { panic(err) }
	assert dbs.any(it.connection_name == 'demo_tree' && it.engine == 'pollytree')
	assert dbs.any(it.connection_name == 'demo_file' && it.engine == 'file')
	assert dbs.any(it.connection_name == 'postgres' && it.is_system)

	// 1b. Create and switch branches via polly CLI JSON path.
	create_branch(polly_bin, inst, tree_path, 'feat/demo', 'main') or { panic(err) }
	switch_branch(polly_bin, inst, tree_path, 'feat/demo') or { panic(err) }
	branches := list_branches(polly_bin, inst, tree_path) or { panic(err) }
	assert branches.any(it.name == 'main' && it.is_default)
	assert branches.any(it.name == 'feat/demo' && it.is_current)
	switch_branch(polly_bin, inst, tree_path, 'main') or { panic(err) }

	// 2. Starting secured pollyd before bootstrap should flag needs_bootstrap.
	mut pm := new_process_manager()
	defer {
		pm.stop_all()
	}
	pm.start(inst, pollyd_bin, fn () {}) or { panic(err) }
	mut saw_bootstrap := false
	for _ in 0 .. 40 {
		rt := pm.snapshot(inst.id, inst.pg_port)
		if rt.needs_bootstrap {
			saw_bootstrap = true
			break
		}
		if rt.status == .error && rt.needs_bootstrap {
			saw_bootstrap = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert saw_bootstrap

	// 3. Bootstrap sysadmin and start pollyd with GitHub REST disabled and S3 API enabled.
	bootstrap_admin(pollyd_bin, inst, 'admin', 'secret123456') or { panic(err) }
	s3_port := 26900 + int(rand.u32n(800) or { 42 })
	inst.github_api_enabled = false
	inst.s3_api_enabled = true
	inst.s3_api_addr = '127.0.0.1:${s3_port}'
	inst.s3_api_region = 'us-east-1'
	inst.s3_api_access_key = 'pollytest'
	inst.s3_api_secret_key = 'pollysecret123'
	inst.db_user = 'admin'
	pm.clear_bootstrap_flag(inst.id)
	pm.start(inst, pollyd_bin, fn () {}) or { panic(err) }
	mut became_running := false
	for _ in 0 .. 60 {
		rt := pm.snapshot(inst.id, inst.pg_port)
		if rt.status == .running && !rt.external {
			became_running = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert became_running
	assert !probe_tcp_port(http_port)
	assert probe_tcp_port(s3_port)

	// 3b. Exercise real S3 API upload -> list -> download -> delete via net.s3.
	src_file := os.join_path(tmp, 'hello.txt')
	dst_file := os.join_path(tmp, 'hello_downloaded.txt')
	os.write_file(src_file, 'hello pollydb s3 files!') or { panic(err) }
	uploaded_key := upload_s3_file(inst, 'demo_tree', 'main', 'docs', src_file) or { panic(err) }
	assert uploaded_key == 'branches/main/docs/hello.txt'
	s3_list := list_s3_files(inst, 'demo_tree', 'main', 'docs/') or { panic(err) }
	assert s3_list.len == 1
	assert s3_list[0].display_key == 'docs/hello.txt'
	download_s3_file(inst, 'demo_tree', uploaded_key, dst_file) or { panic(err) }
	assert (os.read_file(dst_file) or { panic(err) }) == 'hello pollydb s3 files!'
	delete_s3_file(inst, 'demo_tree', uploaded_key) or { panic(err) }
	s3_after := list_s3_files(inst, 'demo_tree', 'main', 'docs/') or { panic(err) }
	assert s3_after.len == 0

	// 4. Gracefully stop pollyd and verify port is released.
	pm.stop(inst.id, fn () {}) or { panic(err) }
	mut stopped := false
	for _ in 0 .. 30 {
		rt := pm.snapshot(inst.id, inst.pg_port)
		if rt.status == .stopped {
			stopped = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert stopped

	// 5. Restart with GitHub REST API enabled and verify GET / returns 200 OK.
	inst.github_api_enabled = true
	inst.s3_api_enabled = false
	pm.start(inst, pollyd_bin, fn () {}) or { panic(err) }
	mut http_ok := false
	for _ in 0 .. 60 {
		if probe_tcp_port(http_port) {
			resp := http.get('http://127.0.0.1:${http_port}/') or {
				time.sleep(100 * time.millisecond)
				continue
			}
			if resp.status_code == 200 && resp.body.contains('"pollyd"') {
				http_ok = true
				break
			}
		}
		time.sleep(100 * time.millisecond)
	}
	assert http_ok
	pm.stop(inst.id, fn () {}) or { panic(err) }
}
