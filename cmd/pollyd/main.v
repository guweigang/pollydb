module main

import os
import os.filelock
import pollypg
import pollymeta
import pollysql
import storage
import strconv
import vsql

const release_version = $d('pollyd_version', '')

fn pollyd_version_string() string {
	if release_version != '' {
		return release_version
	}
	// @VMOD_FILE is a compile-time string, even for non-production builds.
	for line in @VMOD_FILE.split_into_lines() {
		trimmed := line.trim_space()
		if trimmed.starts_with('version:') {
			val := trimmed.all_after('version:').trim_space().trim("'\"")
			if val != '' {
				return val
			}
		}
	}
	return 'unknown'
}

const usage = 'Usage:
  pollyd --version
  pollyd auth-bootstrap USER  # reads the password from stdin
  pollyd attach NAME PATH [s3://bucket/prefix]
  pollyd detach NAME
  pollyd auth-import DATABASE
  pollyd [--pg-port PORT] [--http-addr ADDR]
  pollyd [--pg-port PORT] REPOSITORY [BRANCH [HTTP_ADDR]]
  pollyd --engine file [--pg-port PORT] PATH
  pollyd --engine memory [--pg-port PORT]
  pollyd --db NAME=ENGINE[:PATH] [--db NAME=ENGINE[:PATH] ...]
         [--pg-port PORT] [--http-addr ADDR]
  pollyd --config PATH [OPTIONS]
  pollyd blob-migrate --config PATH --db NAME=pollytree:PATH [--apply [--prune-local]]
  pollyd blob-gc --config PATH --db NAME=pollytree:PATH [--apply --exclusive-prefix]
  pollyd s3-import --config PATH --database NAME --from REPOSITORY

PostgreSQL listens on 127.0.0.1:5432 by default.
PollyTree also provides the PollyLink HTTP API on 127.0.0.1:19191 by default.
In named mode, connect with dbname=NAME. Use a repository or file path
for the pollytree and file engines. Memory databases use NAME=memory.
Without a database argument, pollyd discovers durable databases from Meta.'

struct DaemonOptions {
	studio             StudioBridge
	engine             pollysql.Engine
	database           string
	branch             string
	http_addr          string
	pg_port            int
	databases          []NamedDatabase
	discover_from_meta bool
	trust_local        bool
	s3                 S3Options
	s3_api             S3ApiOptions
	blob_store         S3Options
}

fn parse_daemon_options(args []string) !DaemonOptions {
	config_path, overrides := split_daemon_config_argument(args)!
	config := load_daemon_config(config_path)!
	mut engine := pollysql.Engine.pollytree
	mut pg_port := config.pg_port
	mut http_addr := config.http_addr
	mut s3 := config.s3
	mut trust_local := config.trust_local
	mut explicit_engine := false
	mut databases := []NamedDatabase{}
	mut positional := []string{}
	mut i := 0
	for i < overrides.len {
		arg := overrides[i]
		i++
		match arg {
			'--trust-local' { trust_local = true }
			'--engine', '--pg-port', '--db', '--http-addr', '--s3-uri', '--s3-region',
			'--s3-databases', '--s3-cache-dir', '--s3-endpoint' {
				if i == overrides.len {
					return error('${arg} requires a value')
				}
				value := overrides[i]
				i++
				match arg {
					'--engine' {
						explicit_engine = true
						engine = pollysql.parse_engine(value)!
					}
					'--pg-port' {
						pg_port = strconv.atoi(value) or { return error('invalid PostgreSQL port: ${value}') }
					}
					'--db' {
						databases << parse_named_database(value)!
					}
					'--http-addr' {
						if value == '' {
							return error('--http-addr requires a listen address')
						}
						http_addr = value
					}
					'--s3-uri' { s3.uri = value }
					'--s3-endpoint' { s3.endpoint = value }
					'--s3-region' { s3.region = value }
					'--s3-databases' { s3.selector = value.split(',') }
					'--s3-cache-dir' { s3.cache_dir = resolve_daemon_path(os.getwd(), value) }
					else {}
				}
			}
			else {
				if arg.starts_with('-') {
					return error('unknown option: ${arg}')
				}
				positional << arg
			}
		}
	}
	if pg_port < 0 || pg_port > 65535 {
		return error('invalid PostgreSQL port: ${pg_port}')
	}
	s3.validate()!
	if trust_local && s3.peer_name != '' {
		return error('Polly-Link S3 sync requires authenticated pollyd')
	}
	validate_database_mounts(databases, s3)!
	meta_studio := config.studio.state_dir != '' && !explicit_engine && positional.len == 0
	if !meta_studio && config.blob_store.uri != '' && databases.len == 0 && (engine != .pollytree || positional.len == 0) {
		return error('blob_store requires explicit local PollyTree repositories')
	}
	if databases.len > 0 || meta_studio {
		if positional.len != 0 || explicit_engine {
			return error('--db cannot be combined with --engine or positional database arguments')
		}
		return DaemonOptions{
			studio:      config.studio
			databases:   databases
			pg_port:     pg_port
			trust_local: trust_local
			s3:          s3
			blob_store:  config.blob_store
			s3_api:      config.s3_api
			http_addr:   if http_addr != '' { http_addr } else { '127.0.0.1:19191' }
		}
	}
	if !explicit_engine && positional.len == 0 {
		return DaemonOptions{
			studio:             config.studio
			discover_from_meta: true
			pg_port:            pg_port
			trust_local:        trust_local
			s3:                 s3
			s3_api:             config.s3_api
			http_addr:          if http_addr != '' { http_addr } else { '127.0.0.1:19191' }
		}
	}
	if s3.selector.len > 0 {
		return error('S3 database selection requires Meta discovery or named databases')
	}
	if http_addr != '' && (engine != .pollytree || positional.len > 2) {
		return error('--http-addr requires a PollyTree HTTP service without a positional HTTP address')
	}
	if config.s3_api.addr != '' && engine != .pollytree {
		return error('s3_api requires a PollyTree repository')
	}
	match engine {
		.pollytree {
			if positional.len > 3 {
				return error('expected at most a repository, branch, and HTTP address')
			}
			return DaemonOptions{
				studio:      config.studio
				engine:      engine
				database:    if positional.len > 0 {
					os.real_path(positional[0])
				} else {
					os.getwd()
				}
				blob_store:  config.blob_store
				s3_api:      config.s3_api
				branch:      if positional.len > 1 { positional[1] } else { '' }
				http_addr:   if positional.len > 2 {
					positional[2]
				} else if http_addr != '' {
					http_addr
				} else {
					'127.0.0.1:19191'
				}
				pg_port:     pg_port
				trust_local: trust_local
			}
		}
		.file {
			if positional.len != 1 {
				return error('the file engine requires one .pollydb path')
			}
			return DaemonOptions{
				studio:      config.studio
				engine:      engine
				database:    os.abs_path(positional[0])
				pg_port:     pg_port
				trust_local: trust_local
			}
		}
		.memory {
			if positional.len != 0 {
				return error('the memory engine does not take a database path')
			}
			return DaemonOptions{
				studio:      config.studio
				engine:      engine
				pg_port:     pg_port
				trust_local: trust_local
			}
		}
	}
}

fn detect_default_branch(root_dir string) string {
	path := os.join_path(root_dir, '.pollydb', 'repo.meta')
	if os.exists(path) {
		repo := storage.Repository.open(path) or { return 'main' }
		return repo.default_branch
	}
	return 'main'
}

fn sql_connections(options DaemonOptions, default_branch string) !pollypg.PgConnectionFactory {
	path := options.database
	match options.engine {
		.pollytree {
			branch := if options.branch == '' { default_branch } else { options.branch }
			return fn [path, default_branch, branch] () !&vsql.Connection {
				return pollysql.open(path, default_branch, branch)
			}
		}
		.file {
			return fn [path] () !&vsql.Connection {
				return pollysql.open_file_database(path)
			}
		}
		.memory {
			mut database := storage.MemoryDatabase.new('main')!
			return fn [mut database] () !&vsql.Connection {
				return pollysql.open_memory(mut database, 'main')
			}
		}
	}
}

fn run_daemon(options DaemonOptions) ! {
	init_gc_tuning()
	start_idle_gc_reclaimer()
	mut registry := pollymeta.open_default()!
	mut lease := ?filelock.FileLock(none)
	if options.trust_local {
		lease = registry.lock_security_setup()!
	}
	defer {
		if mut guard := lease {
			guard.release()
		}
	}
	state := registry.read_security()!
	secured := state.users.len > 0
	if !secured && options.s3_api.addr != '' {
		return error('s3_api requires authenticated pollyd')
	}
	if !secured && !options.trust_local {
		return error('initialize PollyHub first with pollyd auth-bootstrap USER')
	}
	if secured && options.trust_local {
		return error('trusted local mode is unavailable after PollyHub initialization')
	}
	roots := blob_roots(options)!
	mut blob_locks := lock_blob_roots(roots, options.blob_store.jobs.exclusive || options.blob_store.jobs.migrate)!
	defer {
		for mut guard_file in blob_locks { guard_file.release() }
	}
	for root in roots {
		storage.mount_blob_s3(root, options.blob_store.object_store()!, options.blob_store.cache_dir,
			options.blob_store.cache_max_bytes)!
	}
	if roots.len > 0 { storage.start_blob_jobs(roots, options.blob_store.jobs)! }
	if options.discover_from_meta {
		run_meta_databases(options, secured)!
		return
	}
	if options.databases.len > 0 || options.studio.state_dir != '' {
		run_named_databases(options, secured)!
		return
	}

	default_branch := if options.engine == .pollytree {
		detect_default_branch(options.database)
	} else {
		'main'
	}
	connections := sql_connections(options, default_branch)!
	mut connection := connections()!
	connection.close()

	mut pg_listener := pollypg.listen_pg(options.pg_port) or {
		return error('PostgreSQL listen failed on 127.0.0.1:${options.pg_port}: ${err}')
	}
	defer {
		pg_listener.close() or {}
	}

	if secured {
		run_secure_single(options, mut registry, default_branch, mut pg_listener, connections)!
		return
	}
	if options.engine == .pollytree {
		start_repository_http(options.database, default_branch, options.http_addr)!
	}
	pollypg.serve_pg_listener(mut pg_listener, connections, false)!
}

fn main() {
	args := if os.args.len > 1 && os.args[1] == '--' { os.args[2..] } else { os.args[1..] }
	if args.len > 0 && args[0] in ['-h', '--help', 'help'] {
		println(usage)
		return
	}
	if args.len > 0 && args[0] in ['-V', '--version', 'version'] {
		println('pollyd ${pollyd_version_string()}')
		return
	}
	if args.len > 0 && args[0] in ['blob-migrate', 'blob-gc'] {
		run_blob_maintenance(args[0], args[1..]) or {
			eprintln('pollyd: ${err}')
			exit(1)
		}
		return
	}
	if args.len > 0 && args[0] in ['attach','detach'] {
		bind_repository(args) or { eprintln('pollyd: ${err}'); exit(1) }
		return
	}
	if args.len > 0 && args[0] == 's3-import' {
		run_s3_import(args[1..]) or {
			eprintln('pollyd: ${err}')
			exit(1)
		}
		return
	}
	if args.len > 0 && args[0] == 'auth-import' {
		if args.len != 2 {
			eprintln('usage: pollyd auth-import DATABASE')
			exit(1)
		}
		registry := pollymeta.open_default() or { panic(err) }
		import_legacy_governance(registry, args[1]) or {
			eprintln('pollyd: ${err}')
			exit(1)
		}
		println('Legacy repository authorization imported into Meta')
		return
	}
	if args.len > 0 && args[0] == 'auth-bootstrap' {
		if args.len != 2 {
			eprintln('usage: pollyd auth-bootstrap USER < password-file')
			exit(1)
		}
		registry := pollymeta.open_default() or { panic(err) }
		bootstrap_sysadmin(registry, args[1], os.get_raw_stdin().bytestr().trim_right('\r\n')) or {
			eprintln('pollyd: ${err}')
			exit(1)
		}
		println('PollyHub system administrator initialized')
		return
	}
	parsed := parse_daemon_options(args) or {
		eprintln('pollyd: ${err}')
		eprintln(usage)
		exit(1)
	}
	run_daemon(parsed) or {
		eprintln('pollyd: ${err}')
		exit(1)
	}
}
