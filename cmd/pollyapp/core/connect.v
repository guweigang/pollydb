module core

import os

pub fn shell_quote(s string) string {
	return "'" + s.replace("'", "'\\''") + "'"
}

pub fn win_cmd_quote(s string) string {
	if s.contains(' ') || s.contains('\t') || s.contains('&') || s.contains('"') {
		return '"' + s.replace('"', '\\"') + '"'
	}
	return s
}

pub fn build_psql_command(psql_bin string, inst InstanceConfig, db_name string) string {
	$if windows {
		return build_windows_psql_command(psql_bin, inst, db_name)
	} $else {
		return build_posix_psql_command(psql_bin, inst, db_name)
	}
}

pub fn build_posix_psql_command(psql_bin string, inst InstanceConfig, db_name string) string {
	exe := if psql_bin.trim_space() != '' { shell_quote(psql_bin.trim_space()) } else { 'psql' }
	target_db := if db_name.trim_space() != '' { db_name.trim_space() } else { 'postgres' }
	mut parts := [exe, '-h', '127.0.0.1', '-p', inst.pg_port.str(), '-d', shell_quote(target_db)]
	if !inst.trust_local && inst.db_user.trim_space() != '' {
		parts << '-U'
		parts << shell_quote(inst.db_user.trim_space())
	}
	return parts.join(' ')
}

pub fn build_windows_psql_command(psql_bin string, inst InstanceConfig, db_name string) string {
	exe := if psql_bin.trim_space() != '' { win_cmd_quote(psql_bin.trim_space()) } else { 'psql' }
	target_db := if db_name.trim_space() != '' { db_name.trim_space() } else { 'postgres' }
	mut parts := [exe, '-h', '127.0.0.1', '-p', inst.pg_port.str(), '-d', win_cmd_quote(target_db)]
	if !inst.trust_local && inst.db_user.trim_space() != '' {
		parts << '-U'
		parts << win_cmd_quote(inst.db_user.trim_space())
	}
	return parts.join(' ')
}

pub fn build_connection_uri(inst InstanceConfig, db_name string) string {
	target_db := if db_name.trim_space() != '' { db_name.trim_space() } else { 'postgres' }
	auth := if !inst.trust_local && inst.db_user.trim_space() != '' {
		'${inst.db_user.trim_space()}@'
	} else {
		''
	}
	return 'postgresql://${auth}127.0.0.1:${inst.pg_port}/${target_db}'
}

pub fn applescript_escape(s string) string {
	return s.replace('\\', '\\\\').replace('"', '\\"')
}

pub fn open_terminal_psql(psql_bin string, inst InstanceConfig, db_name string) !string {
	cmd := build_psql_command(psql_bin, inst, db_name)
	target_db := if db_name.trim_space() != '' { db_name.trim_space() } else { 'postgres' }
	$if macos {
		escaped := applescript_escape(cmd)
		mut p := os.new_process('/usr/bin/osascript')
		defer {
			p.close()
		}
		p.set_args([
			'-e',
			'tell application "Terminal" to activate',
			'-e',
			'tell application "Terminal" to do script "${escaped}"',
		])
		p.set_redirect_stdio()
		p.run()
		stderr := p.stderr_slurp()
		p.wait()
		if p.code != 0 {
			return error('无法打开 Terminal.app: ${stderr.trim_space()}')
		}
		return cmd
	} $else $if windows {
		// Prefer Windows Terminal (wt.exe), fall back to classic cmd.exe window.
		if wt := os.find_abs_path_of_executable('wt.exe') {
			mut p := os.new_process(wt)
			p.set_args(['new-tab', '--title', 'PollyDB - ${target_db}', 'cmd.exe', '/K', cmd])
			p.run()
			if p.err == '' {
				return cmd
			}
			p.close()
		}
		cmd_exe := os.find_abs_path_of_executable('cmd.exe') or { r'C:\Windows\System32\cmd.exe' }
		mut p := os.new_process(cmd_exe)
		p.set_args(['/C', 'start', 'PollyDB - ${target_db}', 'cmd.exe', '/K', cmd])
		p.run()
		if p.err != '' {
			err_msg := p.err
			p.close()
			return error('无法打开 Windows 终端: ${err_msg}')
		}
		return cmd
	} $else {
		return error('当前平台不支持自动唤起终端，请手动运行: ${cmd}')
	}
}
