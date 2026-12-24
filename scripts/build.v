module main

import os

// V's generated C can refer to stdio functions as external symbols.
#flag windows -llegacy_stdio_definitions

const product_sources = {
	'polly':    'cmd/polly'
	'pollyd':   'cmd/pollyd'
	'pollyapp': 'cmd/pollyapp'
}
const demo_sources = {
	'agentview':  'cmd/agentview_cli'
	'ai_pr_demo': 'cmd/ai_pr_demo'
}
const test_paths = [
	'storage/',
	'memory/',
	'query/',
	'agentview/',
	'pollysql/',
	'pollylink/',
	'pollypg/',
	'pollymeta/',
	'vsql/sql_test.v',
	'vsql/scan_test.v',
	'cmd/',
]
const usage = 'Usage: v run scripts/build.v <build|headless|test|polly|pollyd|pollyapp|agentview|ai_pr_demo> [V build flags]'

fn main() {
	if os.args.len < 2 || os.args[1] == '--help' {
		println(usage)
		return
	}
	$if windows {
		// Apply to compiler tools launched by V as well as the built executables.
		link_options := os.getenv('_LINK_')
		os.setenv('_LINK_', '${link_options} legacy_stdio_definitions.lib'.trim_space(), true)
	}
	os.chdir(@VMODROOT) or {
		eprintln(err)
		exit(1)
	}
	run_target(os.args[1], os.args[2..]) or {
		eprintln(err)
		exit(1)
	}
}

fn run_target(target string, flags []string) ! {
	match target {
		'test' {
			build_pgwire()!
			mut args := native_compiler_flags(flags)
			args << 'test'
			args << test_paths
			run_v(args)!
		}
		'build', 'headless' {
			build_pgwire()!
			build_binary('polly', product_sources['polly'], 'build', flags)!
			build_binary('pollyd', product_sources['pollyd'], 'build', flags)!
			if target == 'build' {
				build_binary('pollyapp', product_sources['pollyapp'], 'build', flags)!
			}
		}
		else {
			if source := product_sources[target] {
				if target in ['polly', 'pollyd'] {
					build_pgwire()!
				}
				build_binary(target, source, 'build', flags)!
			} else if source := demo_sources[target] {
				build_binary(target, source, os.join_path('build', 'demos'), flags)!
			} else {
				return error('Unknown target ${target}\n${usage}')
			}
		}
	}
}

fn build_binary(target string, source string, output_dir string, flags []string) ! {
	os.mkdir_all(output_dir)!
	suffix := if os.user_os() == 'windows' { '.exe' } else { '' }
	output := os.join_path(output_dir, target + suffix)
	mut args := flags.clone()
	if target in product_sources || os.user_os() == 'windows' {
		args = native_compiler_flags(flags)
	}
	if target == 'pollyd' && '-prod' !in args && '-g' !in args && '-cg' !in args && '-debug' !in args {
		args << '-prod'
	}
	args << ['-o', output, source]
	run_v(args)!
}

fn native_compiler_flags(flags []string) []string {
	mut selected := flags.clone()
	mut compiler := if os.user_os() == 'windows' { 'clang-cl' } else { 'cc' }
	index := flags.index('-cc')
	if index < 0 {
		selected.prepend(['-cc', compiler])
	} else if index + 1 < flags.len {
		compiler = os.file_name(flags[index + 1])
	}
	if os.user_os() == 'windows' && compiler.to_lower() in ['clang-cl', 'clang-cl.exe'] {
		// Vmarkdown's C callback differs only in const qualification.
		header := os.quoted_path(os.join_path(@VMODROOT, 'scripts', 'windows_clang_compat.h'))
		selected << ['-cflags',
			'-include ${header} /clang:-Wno-error=incompatible-function-pointer-types']
	}
	return selected
}

fn build_pgwire() ! {
	cargo := os.find_abs_path_of_executable('cargo') or {
		return error('Cargo is required to build the PostgreSQL server: ${err.msg()}')
	}
	run_tool(cargo, ['build', '--locked', '--release', '--manifest-path',
		'thirdparty/pgwire_bridge/Cargo.toml', '--target-dir', 'build/pgwire'])!
}

fn run_v(args []string) ! {
	run_tool(@VEXE, args)!
}

fn run_tool(path string, args []string) ! {
	mut compiler := os.new_process(path)
	defer {
		compiler.close()
	}
	compiler.set_args(args)
	compiler.wait()
	if compiler.err != '' {
		return error(compiler.err)
	}
	if compiler.code != 0 {
		return error('${os.file_name(path)} exited with status ${compiler.code}')
	}
}
