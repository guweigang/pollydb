module core

import os
import x.json2

pub struct DatabaseInfo {
pub:
	id              string
	connection_name string
	engine          string
	location        string
	default_branch  string
	state           string
	is_system       bool
}

struct MetaDatabaseRecord {
	id              string
	connection_name string
	engine          string
	location        string
	default_branch  string
	state           string
	is_system       bool
}

pub fn valid_db_name(name string) bool {
	if name == '' || name.len > 63 {
		return false
	}
	for ch in name.bytes() {
		if !((ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`) || (ch >= `0` && ch <= `9`)
			|| ch == `_` || ch == `-`) {
			return false
		}
	}
	return true
}

pub fn parse_meta_databases_json(raw string) ![]DatabaseInfo {
	trimmed := raw.trim_space()
	mut items := []DatabaseInfo{}
	if trimmed != '' && trimmed != '[]' {
		records := json2.decode[[]MetaDatabaseRecord](trimmed)!
		for rec in records {
			if rec.connection_name == '' || rec.state != 'open' {
				continue
			}
			items << DatabaseInfo{
				id:              rec.id
				connection_name: rec.connection_name
				engine:          rec.engine
				location:        rec.location
				default_branch:  rec.default_branch
				state:           rec.state
				is_system:       rec.is_system
			}
		}
	}
	items.sort(a.connection_name < b.connection_name)
	// Always append maintenance database like Postgres.app shows `postgres`.
	if !items.any(it.connection_name == 'postgres') {
		items << DatabaseInfo{
			id:              'system-postgres'
			connection_name: 'postgres'
			engine:          'system'
			location:        ''
			default_branch:  'main'
			state:           'open'
			is_system:       true
		}
	}
	return items
}

pub fn list_databases(polly_bin string, inst InstanceConfig) ![]DatabaseInfo {
	if polly_bin == '' {
		return error('未找到 polly 可执行文件，请先运行 make polly 或在设置中指定路径')
	}
	meta_dir := inst.effective_meta_dir()
	os.mkdir_all(meta_dir)!
	out := run_command_with_meta(polly_bin, ['--json', 'meta', 'list'], meta_dir, '')!
	return parse_meta_databases_json(out)
}

pub fn create_database(polly_bin string, inst InstanceConfig, name string, engine string, custom_path string) !string {
	if polly_bin == '' {
		return error('未找到 polly 可执行文件，请先运行 make polly 或在设置中指定路径')
	}
	clean_name := name.trim_space()
	if !valid_db_name(clean_name) {
		return error('数据库名不合法（仅支持字母、数字、下划线和连字符，长度 1~63）')
	}
	if clean_name == 'postgres' {
		return error('postgres 为系统保留数据库名')
	}
	clean_engine := if engine.trim_space() == '' { 'pollytree' } else { engine.trim_space() }
	if clean_engine !in ['pollytree', 'file'] {
		return error('不支持的引擎类型: ${clean_engine}')
	}
	target := resolve_new_database_path(inst, clean_name, clean_engine, custom_path)
	meta_dir := inst.effective_meta_dir()
	os.mkdir_all(meta_dir)!
	mut args := []string{}
	if clean_engine == 'file' {
		os.mkdir_all(os.dir(target))!
		args = ['init', '--engine', 'file', target]
	} else {
		os.mkdir_all(target)!
		args = ['init', target]
	}
	run_command_with_meta(polly_bin, args, meta_dir, '')!
	return target
}

pub fn resolve_new_database_path(inst InstanceConfig, name string, engine string, custom_path string) string {
	trimmed := custom_path.trim_space()
	if trimmed != '' {
		expanded := expand_home(trimmed)
		if engine == 'file' && !expanded.ends_with('.pollydb') {
			return os.abs_path(expanded + '.pollydb')
		}
		return os.abs_path(expanded)
	}
	base := inst.effective_data_dir()
	if engine == 'file' {
		return os.join_path(base, '${name}.pollydb')
	}
	return os.join_path(base, name)
}

pub fn bootstrap_admin(pollyd_bin string, inst InstanceConfig, username string, password string) !string {
	if pollyd_bin == '' {
		return error('未找到 pollyd 可执行文件，请先运行 make pollyd 或在设置中指定路径')
	}
	user := username.trim_space()
	if user == '' {
		return error('管理员用户名不能为空')
	}
	if password == '' {
		return error('管理员密码不能为空')
	}
	meta_dir := inst.effective_meta_dir()
	os.mkdir_all(meta_dir)!
	return run_command_with_meta(pollyd_bin, ['auth-bootstrap', user], meta_dir, password + '\n')
}

fn run_command_with_meta(executable string, args []string, meta_dir string, stdin_payload string) !string {
	mut p := os.new_process(executable)
	defer {
		p.close()
	}
	mut env := os.environ()
	env['POLLYTREE_META_DIR'] = meta_dir
	p.set_environment(env)
	p.set_args(args)
	p.set_redirect_stdio()
	p.run()
	if stdin_payload != '' {
		p.stdin_write(stdin_payload)
	}
	os.fd_close(p.stdio_fd[0])
	p.stdio_fd[0] = -1
	stdout := p.stdout_slurp()
	stderr := p.stderr_slurp()
	p.wait()
	if p.code != 0 {
		detail := if stderr.trim_space() != '' {
			stderr.trim_space()
		} else if stdout.trim_space() != '' {
			stdout.trim_space()
		} else {
			'命令退出码 ${p.code}'
		}
		return error(detail)
	}
	return stdout
}
