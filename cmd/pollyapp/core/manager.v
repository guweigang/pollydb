module core

import net
import os
import sync
import time

pub const max_log_lines = 400
pub const bootstrap_error_marker = 'auth-bootstrap'

pub enum InstanceStatus {
	stopped
	starting
	running
	conflict
	error
}

pub struct PortOwner {
pub:
	command string
	pid     int
}

pub struct InstanceRuntime {
pub mut:
	status            InstanceStatus = .stopped
	pid               int
	external          bool
	conflict_process  string
	conflict_pid      int
	last_error        string
	needs_bootstrap   bool
	log_lines         []string
	log_path          string
}

struct ManagedProcess {
mut:
	process   &os.Process = unsafe { nil }
	stopping  bool
	runtime   InstanceRuntime
}

struct PortProbeCache {
	checked_at_ms i64
	occupied      bool
	owner         PortOwner
}

@[heap]
pub struct ProcessManager {
mut:
	mu         &sync.Mutex = sync.new_mutex()
	processes  map[string]&ManagedProcess
	port_cache map[int]PortProbeCache
}

pub fn new_process_manager() &ProcessManager {
	return &ProcessManager{}
}

pub struct PollydLaunchSpec {
pub:
	args                []string
	extra_env           map[string]string
	managed_config_toml string
	managed_config_path string
}

fn toml_quote(s string) string {
	return '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'
}

pub fn render_managed_s3_toml(inst InstanceConfig) string {
	http_val := if inst.github_api_enabled { inst.http_addr.trim_space() } else { 'off' }
	region := if inst.s3_api_region.trim_space() != '' {
		inst.s3_api_region.trim_space()
	} else {
		'us-east-1'
	}
	access_key := if inst.s3_api_access_key.trim_space() != '' {
		inst.s3_api_access_key.trim_space()
	} else {
		'polly'
	}
	user := inst.effective_s3_user()
	mut out := 'pg_port = ${inst.pg_port}\nhttp_addr = ${toml_quote(http_val)}\n\n[s3_api]\naddr = ${toml_quote(inst.s3_api_addr.trim_space())}\nregion = ${toml_quote(region)}\naccess_key_id = ${toml_quote(access_key)}\nsecret_env = "POLLY_S3_API_SECRET"\nuser = ${toml_quote(user)}\ndatabases = "*"\n'

	if inst.effective_blob_store_backend() == 's3' {
		blob_region := if inst.blob_store_region.trim_space() != '' {
			inst.blob_store_region.trim_space()
		} else {
			'us-east-1'
		}
		out += '\n[blob_store]\nbackend = "s3"\nuri = ${toml_quote(inst.blob_store_uri.trim_space())}\nregion = ${toml_quote(blob_region)}\n'
		if inst.blob_store_endpoint.trim_space() != '' {
			out += 'endpoint = ${toml_quote(inst.blob_store_endpoint.trim_space())}\n'
		}
		cache_dir := inst.effective_blob_cache_dir()
		if cache_dir != '' {
			out += 'cache_dir = ${toml_quote(cache_dir)}\n'
		}

	} else {
		out += '\n[blob_store]\nbackend = "local"\n'
	}
	return out
}

pub fn build_pollyd_launch_with_dbs(inst InstanceConfig, local_dbs []DatabaseInfo) PollydLaunchSpec {
	mut args := []string{}
	mut extra_env := map[string]string{}
	mut managed_toml := ''
	mut managed_path := ''

	cfg_path := inst.config_path.trim_space()
	if cfg_path != '' {
		args << '--config'
		args << os.abs_path(expand_home(cfg_path))
	} else if inst.s3_api_enabled {
		managed_path = inst.managed_config_path()
		managed_toml = render_managed_s3_toml(inst)
		args << '--config'
		args << managed_path
		if inst.effective_blob_store_backend() == 's3' {
			// Pass the live Meta selection only for this shared-prefix process.
			for db in local_dbs {
				if !db.is_system && db.engine == 'pollytree' && db.location != '' && !db.location.starts_with('s3://') {
					args << ['--db', db.connection_name + '=pollytree:' + db.location]
				}
			}
		}
		secret := if inst.s3_api_secret_key.trim_space() != '' {
			inst.s3_api_secret_key.trim_space()
		} else {
			generate_s3_secret()
		}
		extra_env['POLLY_S3_API_SECRET'] = secret
	}

	args << '--pg-port'
	args << inst.pg_port.str()
	args << '--http-addr'
	if inst.github_api_enabled && inst.http_addr.trim_space() != '' {
		args << inst.http_addr.trim_space()
	} else {
		args << 'off'
	}
	if inst.trust_local {
		args << '--trust-local'
	}
	return PollydLaunchSpec{
		args:                args
		extra_env:           extra_env
		managed_config_toml: managed_toml
		managed_config_path: managed_path
	}
}

pub fn build_pollyd_launch(inst InstanceConfig) PollydLaunchSpec {
	return build_pollyd_launch_with_dbs(inst, [])
}

pub fn build_pollyd_args(inst InstanceConfig) []string {
	return build_pollyd_launch(inst).args
}

pub fn detect_needs_bootstrap(text string) bool {
	lower := text.to_lower()
	return lower.contains('initialize pollyhub first') || lower.contains(bootstrap_error_marker)
}

pub fn parse_lsof_port_owner(raw string) PortOwner {
	mut pid := 0
	mut cmd := ''
	for line in raw.replace('\r\n', '\n').split('\n') {
		if line.len < 2 {
			continue
		}
		match line[0] {
			`p` {
				if pid == 0 {
					pid = line[1..].int()
				}
			}
			`c` {
				if cmd == '' {
					cmd = line[1..].trim_space()
				}
			}
			else {}
		}
		if pid > 0 && cmd != '' {
			break
		}
	}
	return PortOwner{
		command: cmd
		pid:     pid
	}
}

pub fn parse_windows_netstat_pid(raw string, port int) int {
	suffix := ':${port}'
	for line in raw.replace('\r\n', '\n').split('\n') {
		fields := line.trim_space().split_any(' \t').filter(it != '')
		// Format: TCP  127.0.0.1:5432  0.0.0.0:0  LISTENING  1234
		if fields.len < 5 {
			continue
		}
		if fields[0].to_upper() != 'TCP' {
			continue
		}
		if fields[3].to_upper() != 'LISTENING' {
			continue
		}
		local_addr := fields[1]
		if local_addr.ends_with(suffix) {
			pid := fields[4].int()
			if pid > 0 {
				return pid
			}
		}
	}
	return 0
}

pub fn parse_windows_tasklist_name(raw string) string {
	for line in raw.replace('\r\n', '\n').split('\n') {
		trimmed := line.trim_space()
		if !trimmed.starts_with('"') {
			continue
		}
		rest := trimmed[1..]
		end := rest.index('"') or { continue }
		name := rest[..end].trim_space()
		if name != '' {
			return name
		}
	}
	return ''
}

pub fn inspect_port_owner(port int) PortOwner {
	$if macos || linux {
		lsof_bin := if os.is_file('/usr/sbin/lsof') {
			'/usr/sbin/lsof'
		} else {
			os.find_abs_path_of_executable('lsof') or { return PortOwner{} }
		}
		mut p := os.new_process(lsof_bin)
		defer {
			p.close()
		}
		p.set_args(['-nP', '-iTCP:${port}', '-sTCP:LISTEN', '-F', 'pc'])
		p.set_redirect_stdio()
		p.run()
		stdout := p.stdout_slurp()
		p.wait()
		return parse_lsof_port_owner(stdout)
	} $else $if windows {
		netstat_bin := os.find_abs_path_of_executable('netstat.exe') or {
			r'C:\Windows\System32\netstat.exe'
		}
		mut np := os.new_process(netstat_bin)
		defer {
			np.close()
		}
		np.set_args(['-ano', '-p', 'TCP'])
		np.set_redirect_stdio()
		np.run()
		ns_out := np.stdout_slurp()
		np.wait()
		pid := parse_windows_netstat_pid(ns_out, port)
		if pid <= 0 {
			return PortOwner{}
		}
		tasklist_bin := os.find_abs_path_of_executable('tasklist.exe') or {
			r'C:\Windows\System32\tasklist.exe'
		}
		mut tp := os.new_process(tasklist_bin)
		defer {
			tp.close()
		}
		tp.set_args(['/FI', 'PID eq ${pid}', '/FO', 'CSV', '/NH'])
		tp.set_redirect_stdio()
		tp.run()
		tl_out := tp.stdout_slurp()
		tp.wait()
		return PortOwner{
			command: parse_windows_tasklist_name(tl_out)
			pid:     pid
		}
	} $else {
		return PortOwner{}
	}
}

pub fn is_pollyd_process(owner PortOwner) bool {
	lower := owner.command.to_lower()
	return lower == 'pollyd' || lower == 'pollyd.exe' || lower.starts_with('pollyd')
}

pub fn inspect_meta_lock_owner(meta_dir string) PortOwner {
	$if macos || linux {
		lsof_bin := if os.is_file('/usr/sbin/lsof') {
			'/usr/sbin/lsof'
		} else {
			os.find_abs_path_of_executable('lsof') or { return PortOwner{} }
		}
		mut lock_files := []string{}
		for name in ['pollyd.lock', 'security-setup.lock'] {
			path := os.join_path(meta_dir, name)
			if os.is_file(path) {
				lock_files << path
			}
		}
		if lock_files.len == 0 {
			return PortOwner{}
		}
		mut args := ['-F', 'pc']
		args << lock_files
		mut p := os.new_process(lsof_bin)
		defer {
			p.close()
		}
		p.set_args(args)
		p.set_redirect_stdio()
		p.run()
		stdout := p.stdout_slurp()
		p.wait()
		owner := parse_lsof_port_owner(stdout)
		if is_pollyd_process(owner) {
			return owner
		}
		return PortOwner{}
	} $else {
		return PortOwner{}
	}
}

fn run_kill_signal(sig string, pid int) (int, string) {
	mut p := os.new_process('/bin/kill')
	defer {
		p.close()
	}
	p.set_args([sig, pid.str()])
	p.set_redirect_stdio()
	p.run()
	err_out := p.stderr_slurp()
	p.wait()
	return p.code, err_out.trim_space()
}

pub fn stop_external_pollyd(pid int) ! {
	if pid <= 1 {
		return error('无效的进程 PID')
	}
	$if macos || linux {
		code, err_out := run_kill_signal('-TERM', pid)
		if code != 0 {
			return error('停止外部 pollyd (PID ${pid}) 失败: ${err_out}')
		}
		for _ in 0 .. 30 {
			chk_code, _ := run_kill_signal('-0', pid)
			if chk_code != 0 {
				return
			}
			time.sleep(100 * time.millisecond)
		}
		run_kill_signal('-KILL', pid)
	} $else $if windows {
		taskkill_bin := os.find_abs_path_of_executable('taskkill.exe') or {
			r'C:\Windows\System32\taskkill.exe'
		}
		mut p := os.new_process(taskkill_bin)
		defer {
			p.close()
		}
		p.set_args(['/PID', pid.str(), '/T', '/F'])
		p.set_redirect_stdio()
		p.run()
		err_out := p.stderr_slurp()
		p.wait()
		if p.code != 0 {
			return error('停止外部 pollyd (PID ${pid}) 失败: ${err_out.trim_space()}')
		}
	} $else {
		return error('当前平台不支持停止外部 pollyd 进程')
	}
}

pub fn probe_tcp_port(port int) bool {
	if port <= 0 || port > 65535 {
		return false
	}
	mut conn := net.dial_tcp('127.0.0.1:${port}') or { return false }
	conn.close() or {}
	return true
}

pub fn (mut pm ProcessManager) start(inst InstanceConfig, pollyd_bin string, on_update fn ()) ! {
	pm.start_with_databases(inst, pollyd_bin, [], on_update)!
}

pub fn (mut pm ProcessManager) start_with_databases(inst InstanceConfig, pollyd_bin string, local_dbs []DatabaseInfo, on_update fn ()) ! {
	if pollyd_bin == '' {
		return error('未找到 pollyd 可执行文件，请先运行 make pollyd 或在设置中指定路径')
	}
	validate_instance_config(inst)!
	if inst.s3_api_enabled && inst.config_path.trim_space() == ''
		&& inst.effective_blob_store_backend() == 's3' {
		has_tree := local_dbs.any(!it.is_system && it.engine == 'pollytree' && it.location != '' && !it.location.starts_with('s3://'))
		if !has_tree {
			return error('使用远端 S3 Blob Store 时需先至少创建一个本地 PollyTree 数据库')
		}
		os.mkdir_all(inst.effective_blob_cache_dir())!
	}
	meta_dir := inst.effective_meta_dir()
	os.mkdir_all(meta_dir)!
	logs_dir := default_logs_dir()
	os.mkdir_all(logs_dir)!
	log_path := os.join_path(logs_dir, '${inst.id}.log')

	pm.mu.@lock()
	if existing := pm.processes[inst.id] {
		if existing.process != unsafe { nil } && existing.process.is_alive() {
			pm.mu.unlock()
			return error('实例已在运行中')
		}
	}
	pm.mu.unlock()

	if probe_tcp_port(inst.pg_port) {
		owner := inspect_port_owner(inst.pg_port)
		if owner.command != '' {
			return error('端口 ${inst.pg_port} 已被 ${owner.command} (PID ${owner.pid}) 占用，请修改端口或先停止冲突服务')
		}
		return error('端口 ${inst.pg_port} 已被其他进程占用，请在 Server Settings 中更换端口')
	}

	meta_owner := inspect_meta_lock_owner(meta_dir)
	if meta_owner.pid > 0 {
		return error('Meta 目录正被另一个 pollyd (PID ${meta_owner.pid}) 占用，请先点击 Stop 停止旧进程或更换独立的 Meta 目录')
	}

	launch := build_pollyd_launch_with_dbs(inst, local_dbs)
	if launch.managed_config_path != '' && launch.managed_config_toml != '' {
		os.mkdir_all(os.dir(launch.managed_config_path))!
		os.write_file(launch.managed_config_path, launch.managed_config_toml)!
	}

	args := launch.args
	mut p := os.new_process(pollyd_bin)
	mut env := os.environ()
	env['POLLYTREE_META_DIR'] = meta_dir
	for k, v in inst.extra_env {
		if k.trim_space() != '' {
			env[k.trim_space()] = v
		}
	}
	for k, v in launch.extra_env {
		env[k] = v
	}
	p.set_environment(env)
	p.set_args(args)
	p.set_redirect_stdio()
	p.run()
	if p.err != '' {
		err_msg := p.err
		p.close()
		return error('启动 pollyd 失败: ${err_msg}')
	}

	stamp := time.now().format_ss()
	mut managed := &ManagedProcess{
		process: p
		runtime: InstanceRuntime{
			status:    .starting
			pid:       p.pid
			log_path:  log_path
			log_lines: ['[${stamp}] Starting: ${pollyd_bin} ${args.join(' ')} (POLLYTREE_META_DIR=${meta_dir})']
		}
	}
	append_log_file(log_path, managed.runtime.log_lines[0])

	pm.mu.@lock()
	pm.processes[inst.id] = managed
	pm.mu.unlock()
	on_update()

	id := inst.id
	pg_port := inst.pg_port
	spawn pm.watch_process(id, pg_port, mut p, log_path, on_update)
}

fn (mut pm ProcessManager) watch_process(id string, pg_port int, mut p os.Process, log_path string, on_update fn ()) {
	// Spawn stderr reader in parallel so neither pipe blocks.
	stderr_reader := spawn pm.drain_pipe(id, log_path, true, mut p, on_update)
	stdout_reader := spawn pm.drain_pipe(id, log_path, false, mut p, on_update)

	// Poll port readiness while process stays alive.
	for _ in 0 .. 300 {
		if !p.is_alive() {
			break
		}
		if probe_tcp_port(pg_port) {
			pm.mu.@lock()
			if mut mp := pm.processes[id] {
				if mp.process == p && !mp.stopping {
					mp.runtime.status = .running
					mp.runtime.last_error = ''
					mp.runtime.needs_bootstrap = false
				}
			}
			pm.mu.unlock()
			on_update()
			break
		}
		time.sleep(100 * time.millisecond)
	}

	p.wait()
	exit_code := p.code
	// Keep descriptors open until the readers have collected the last
	// diagnostic, including auth-bootstrap from a short-lived daemon.
	stderr_reader.wait()
	stdout_reader.wait()
	p.close()

	pm.mu.@lock()
	if mut mp := pm.processes[id] {
		if mp.process == p {
			mp.process = unsafe { nil }
			mp.runtime.pid = 0
			stamp := time.now().format_ss()
			if mp.stopping {
				mp.stopping = false
				mp.runtime.status = .stopped
				mp.runtime.last_error = ''
				line := '[${stamp}] Stopped pollyd.'
				push_log_line(mut mp.runtime.log_lines, line)
				append_log_file(log_path, line)
			} else if exit_code != 0 {
				mp.runtime.status = .error
				joined := mp.runtime.log_lines.join('\n')
				if detect_needs_bootstrap(joined) {
					mp.runtime.needs_bootstrap = true
					mp.runtime.last_error = '需要先初始化管理员账号（auth-bootstrap）或启用本地免密模式（--trust-local）'
				} else if mp.runtime.last_error == '' {
					mp.runtime.last_error = 'pollyd 异常退出 (code ${exit_code})'
				}
				line := '[${stamp}] pollyd exited with code ${exit_code}'
				push_log_line(mut mp.runtime.log_lines, line)
				append_log_file(log_path, line)
			} else {
				mp.runtime.status = .stopped
				line := '[${stamp}] pollyd exited cleanly.'
				push_log_line(mut mp.runtime.log_lines, line)
				append_log_file(log_path, line)
			}
		}
	}
	pm.mu.unlock()
	on_update()
}

fn (mut pm ProcessManager) drain_pipe(id string, log_path string, is_stderr bool, mut p os.Process, on_update fn ()) {
	for {
		chunk := if is_stderr { p.stderr_read() } else { p.stdout_read() }
		if chunk.len == 0 {
			if !p.is_alive() {
				break
			}
			time.sleep(40 * time.millisecond)
			continue
		}
		lines := chunk.replace('\r\n', '\n').split('\n')
		pm.mu.@lock()
		if mut mp := pm.processes[id] {
			for raw in lines {
				trimmed := raw.trim_right('\r')
				if trimmed == '' {
					continue
				}
				push_log_line(mut mp.runtime.log_lines, trimmed)
				append_log_file(log_path, trimmed)
				if is_stderr {
					mp.runtime.last_error = trimmed
					if detect_needs_bootstrap(trimmed) {
						mp.runtime.needs_bootstrap = true
					}
				}
			}
		}
		pm.mu.unlock()
		on_update()
	}
}

pub fn (mut pm ProcessManager) stop_instance(inst InstanceConfig, on_update fn ()) ! {
	mut target := unsafe { &os.Process(nil) }
	pm.mu.@lock()
	if mut mp := pm.processes[inst.id] {
		if mp.process != unsafe { nil } && mp.process.is_alive() {
			mp.stopping = true
			target = mp.process
		} else {
			mp.runtime.status = .stopped
			mp.runtime.pid = 0
		}
	}
	pm.mu.unlock()
	if target != unsafe { nil } {
		target.signal_term()
		for _ in 0 .. 30 {
			if !target.is_alive() {
				break
			}
			time.sleep(100 * time.millisecond)
		}
		if target.is_alive() {
			target.signal_kill()
		}
		pm.invalidate_port_cache(inst.pg_port)
		on_update()
		return
	}
	// If no managed child, allow stopping an orphaned/external pollyd holding this instance's Meta lock or port.
	meta_owner := inspect_meta_lock_owner(inst.effective_meta_dir())
	if meta_owner.pid > 0 {
		stop_external_pollyd(meta_owner.pid)!
		pm.invalidate_port_cache(inst.pg_port)
		on_update()
		return
	}
	if probe_tcp_port(inst.pg_port) {
		port_owner := inspect_port_owner(inst.pg_port)
		if is_pollyd_process(port_owner) && port_owner.pid > 0 {
			stop_external_pollyd(port_owner.pid)!
			pm.invalidate_port_cache(inst.pg_port)
			on_update()
			return
		}
	}
	on_update()
}

pub fn (mut pm ProcessManager) invalidate_port_cache(port int) {
	pm.mu.@lock()
	pm.port_cache.delete(port)
	pm.mu.unlock()
}

pub fn (mut pm ProcessManager) stop(id string, on_update fn ()) ! {
	mut target := unsafe { &os.Process(nil) }
	pm.mu.@lock()
	if mut mp := pm.processes[id] {
		if mp.process != unsafe { nil } && mp.process.is_alive() {
			mp.stopping = true
			target = mp.process
		} else {
			mp.runtime.status = .stopped
			mp.runtime.pid = 0
		}
	}
	pm.mu.unlock()
	if target != unsafe { nil } {
		target.signal_term()
		for _ in 0 .. 30 {
			if !target.is_alive() {
				break
			}
			time.sleep(100 * time.millisecond)
		}
		if target.is_alive() {
			target.signal_kill()
		}
	}
	on_update()
}

pub fn (mut pm ProcessManager) stop_all() {
	mut targets := []&os.Process{}
	pm.mu.@lock()
	for _, mut mp in pm.processes {
		if mp.process != unsafe { nil } && mp.process.is_alive() {
			mp.stopping = true
			targets << mp.process
		}
	}
	pm.mu.unlock()
	for mut t in targets {
		t.signal_term()
	}
	for _ in 0 .. 20 {
		if !targets.any(it.is_alive()) {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	for mut t in targets {
		if t.is_alive() {
			t.signal_kill()
		}
	}
}

pub fn (mut pm ProcessManager) snapshot(id string, pg_port int) InstanceRuntime {
	return pm.runtime_snapshot(id, pg_port, true)
}

pub fn (mut pm ProcessManager) cached_snapshot(id string, pg_port int) InstanceRuntime {
	return pm.runtime_snapshot(id, pg_port, false)
}

fn (mut pm ProcessManager) runtime_snapshot(id string, pg_port int, probe bool) InstanceRuntime {
	pm.mu.@lock()
	mut rt := if mp := pm.processes[id] {
		InstanceRuntime{
			status:          mp.runtime.status
			pid:             mp.runtime.pid
			external:        mp.runtime.external
			last_error:      mp.runtime.last_error
			needs_bootstrap: mp.runtime.needs_bootstrap
			log_lines:       mp.runtime.log_lines.clone()
			log_path:        mp.runtime.log_path
		}
	} else {
		InstanceRuntime{
			log_path: os.join_path(default_logs_dir(), '${id}.log')
		}
	}
	has_managed := if mp := pm.processes[id] {
		mp.process != unsafe { nil } && mp.process.is_alive()
	} else {
		false
	}
	pm.mu.unlock()

	if !has_managed {
		now_ms := time.ticks()
		pm.mu.@lock()
		cached := pm.port_cache[pg_port] or { PortProbeCache{} }
		pm.mu.unlock()
		mut occupied := cached.occupied
		mut owner := cached.owner
		if probe && (cached.checked_at_ms == 0 || now_ms - cached.checked_at_ms >= 1200) {
			occupied = probe_tcp_port(pg_port)
			owner = PortOwner{}
			if occupied {
				owner = inspect_port_owner(pg_port)
			}
			pm.mu.@lock()
			pm.port_cache[pg_port] = PortProbeCache{
				checked_at_ms: now_ms
				occupied:      occupied
				owner:         owner
			}
			pm.mu.unlock()
		}
		if occupied {
			if is_pollyd_process(owner) {
				rt.status = .running
				rt.external = true
				rt.pid = owner.pid
			} else {
				rt.status = .conflict
				rt.external = false
				rt.conflict_process = if owner.command != '' { owner.command } else { 'unknown' }
				rt.conflict_pid = owner.pid
				rt.last_error = '端口 ${pg_port} 已被 ${rt.conflict_process} (PID ${owner.pid}) 占用，请在 Server Settings 中修改端口'
			}
		} else if (rt.status == .running && rt.external) || rt.status == .conflict {
			rt.status = .stopped
			rt.external = false
			rt.conflict_process = ''
			rt.conflict_pid = 0
		}
	}
	return rt
}

pub fn (mut pm ProcessManager) clear_logs(id string) {
	pm.mu.@lock()
	if mut mp := pm.processes[id] {
		mp.runtime.log_lines = []string{}
		mp.runtime.last_error = ''
		mp.runtime.needs_bootstrap = false
	}
	pm.mu.unlock()
}

pub fn (mut pm ProcessManager) clear_bootstrap_flag(id string) {
	pm.mu.@lock()
	if mut mp := pm.processes[id] {
		mp.runtime.needs_bootstrap = false
		mp.runtime.last_error = ''
	}
	pm.mu.unlock()
}

fn push_log_line(mut lines []string, line string) {
	lines << line
	if lines.len > max_log_lines {
		lines = lines[lines.len - max_log_lines..].clone()
	}
}

fn append_log_file(path string, line string) {
	if path == '' {
		return
	}
	mut f := os.open_append(path) or { return }
	defer {
		f.close()
	}
	f.writeln(line) or {}
}
