module core

import os

pub struct ResolvedBinaries {
pub:
	pollyd         string
	polly          string
	psql           string
	pollyd_version string
	pollyd_bundled bool
	polly_bundled  bool
}

pub fn bundled_bin_dir() string {
	exe := os.real_path(os.executable())
	return os.dir(exe)
}

pub fn resolve_binaries(cfg AppConfig) ResolvedBinaries {
	bin_dir := bundled_bin_dir()
	pollyd := resolve_binary(cfg.pollyd_path, 'pollyd', local_polly_candidates('pollyd',
		bin_dir))
	polly := resolve_binary(cfg.polly_path, 'polly', local_polly_candidates('polly', bin_dir))
	psql := resolve_binary(cfg.psql_path, 'psql', platform_psql_candidates())
	return ResolvedBinaries{
		pollyd:         pollyd
		polly:          polly
		psql:           psql
		pollyd_version: detect_pollyd_version(pollyd)
		pollyd_bundled: pollyd != '' && os.dir(pollyd) == bin_dir
		polly_bundled:  polly != '' && os.dir(polly) == bin_dir
	}
}

pub fn parse_pollyd_version_output(raw string) string {
	for line in raw.replace('\r\n', '\n').split('\n') {
		trimmed := line.trim_space()
		if trimmed == '' {
			continue
		}
		if trimmed.to_lower().starts_with('pollyd ') {
			ver := trimmed[7..].trim_space().trim_left('vV')
			if ver != '' {
				return ver
			}
		}
		// Fallback: single version token like "0.1.0" or "v0.1.0"
		token := trimmed.trim_left('vV')
		if token.len > 0 && token[0] >= `0` && token[0] <= `9` && token.contains('.') {
			return token.all_before(' ')
		}
	}
	return ''
}

pub fn detect_pollyd_version(pollyd_bin string) string {
	if pollyd_bin == '' || !is_runnable_file(pollyd_bin) {
		return ''
	}
	mut p := os.new_process(pollyd_bin)
	defer {
		p.close()
	}
	p.set_args(['--version'])
	p.set_redirect_stdio()
	p.run()
	stdout := p.stdout_slurp()
	p.wait()
	if p.code != 0 {
		return ''
	}
	return parse_pollyd_version_output(stdout)
}

fn is_runnable_file(path string) bool {
	if !os.is_file(path) {
		return false
	}
	$if windows {
		return true
	} $else {
		return os.is_executable(path)
	}
}

fn resolve_binary(override string, name string, extra_candidates []string) string {
	trimmed := override.trim_space()
	if trimmed != '' {
		expanded := expand_home(trimmed)
		if os.is_file(expanded) {
			return os.abs_path(expanded)
		}
		if found := os.find_abs_path_of_executable(expanded) {
			return found
		}
		return expanded
	}
	for candidate in extra_candidates {
		if is_runnable_file(candidate) {
			return os.real_path(candidate)
		}
	}
	if found := os.find_abs_path_of_executable(name) {
		return found
	}
	return ''
}

fn local_polly_candidates(name string, exe_dir string) []string {
	suffix := $if windows { '.exe' } $else { '' }
	bin := name + suffix
	mut candidates := []string{}
	if exe_dir != '' {
		// Highest priority: sibling binary inside PollyDB.app/Contents/MacOS/ or PollyDB-win64/ or build/
		candidates << os.join_path(exe_dir, bin)
		candidates << os.join_path(exe_dir, 'build', bin)
		candidates << os.join_path(os.dir(exe_dir), 'build', bin)
	}
	cwd := os.getwd()
	if cwd != '' {
		candidates << os.join_path(cwd, 'build', bin)
		candidates << os.join_path(cwd, bin)
	}
	return candidates
}

fn platform_psql_candidates() []string {
	$if windows {
		return windows_psql_candidates()
	} $else {
		return macos_psql_candidates()
	}
}

fn windows_psql_candidates() []string {
	mut candidates := []string{}
	pf := os.getenv('ProgramFiles')
	pf86 := os.getenv('ProgramFiles(x86)')
	for base in [pf, pf86, r'C:\Program Files', r'C:\Program Files (x86)'] {
		if base == '' {
			continue
		}
		pg_root := os.join_path(base, 'PostgreSQL')
		if os.is_dir(pg_root) {
			mut entries := os.ls(pg_root) or { []string{} }
			entries.sort(a > b) // Prefer newest PostgreSQL version
			for entry in entries {
				candidates << os.join_path(pg_root, entry, 'bin', 'psql.exe')
			}
		}
	}
	home := os.home_dir()
	if home != '' {
		candidates << os.join_path(home, 'scoop', 'shims', 'psql.exe')
	}
	candidates << r'C:\ProgramData\chocolatey\bin\psql.exe'
	return candidates
}

fn macos_psql_candidates() []string {
	mut candidates := [
		'/Applications/Postgres.app/Contents/Versions/latest/bin/psql',
		'/opt/homebrew/bin/psql',
		'/usr/local/bin/psql',
		'/opt/homebrew/opt/libpq/bin/psql',
		'/usr/local/opt/libpq/bin/psql',
	]
	versions_dir := '/Applications/Postgres.app/Contents/Versions'
	if os.is_dir(versions_dir) {
		entries := os.ls(versions_dir) or { []string{} }
		for entry in entries {
			candidates << os.join_path(versions_dir, entry, 'bin', 'psql')
		}
	}
	return candidates
}

pub fn expand_home(path string) string {
	if path == '~' {
		return os.home_dir()
	}
	if path.starts_with('~/') || path.starts_with(r'~\') {
		return os.join_path(os.home_dir(), path[2..])
	}
	return path
}
