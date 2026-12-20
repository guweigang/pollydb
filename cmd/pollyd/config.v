module main

import os
import pollylink
import pollymeta
import storage
import toml

struct DaemonConfig {
mut:
	studio StudioBridge
	pg_port     int = 5432
	http_addr   string
	trust_local bool
	s3          S3Options
	s3_api      S3ApiOptions
	blob_store  S3Options
}

struct S3Options {
mut:
	managed_prefix string
	cache_max_bytes i64 = 1073741824
	jobs storage.BlobMaintenanceOptions
	uri         string
	region      string
	selector    []string
	cache_dir   string
	endpoint    string
	peer_config string
	peer_name   string
	peer_sync   pollylink.S3SyncConfig
}

fn split_daemon_config_argument(args []string) !(string, []string) {
	mut path := ''
	mut overrides := []string{cap: args.len}
	mut index := 0
	for index < args.len {
		arg := args[index]
		index++
		if arg == '--config' {
			if path != '' {
				return error('--config can only be supplied once')
			}
			if index == args.len || args[index] == '' || args[index].starts_with('--') {
				return error('--config requires a path')
			}
			path = args[index]
			index++
			continue
		}
		overrides << arg
		if arg in ['--engine', '--pg-port', '--db', '--http-addr', '--s3-uri', '--s3-region',
			'--s3-databases', '--s3-cache-dir', '--s3-endpoint'] && index < args.len {
			overrides << args[index]
			index++
		}
	}
	return path, overrides
}

fn load_daemon_config(path string) !DaemonConfig {
	if path == '' {
		return DaemonConfig{}
	}
	config_path := os.abs_path(path)
	return read_daemon_config(config_path) or { return error('${path}: ${err.msg()}') }
}

fn read_daemon_config(path string) !DaemonConfig {
	doc := toml.parse_file(path)!
	base := os.dir(path)
	mut config := DaemonConfig{}
	for field, value in toml.ast_to_any(doc.ast.table).as_map() {
		match field {
			'pg_port' {
				if value !is int && value !is i64 {
					return error('pg_port must be an integer')
				}
				port := value.i64()
				config.pg_port = if port >= 0 && port <= 65535 { int(port) } else { -1 }
			}
			'studio' {
				if value !is map[string]toml.Any { return error('studio must be a table') }
				for key, item in value {
					match key {
						'database' { config.studio.database = config_string(item, 'studio.database')! }
						'state_dir' { config.studio.state_dir = resolve_daemon_path(base, config_string(item, 'studio.state_dir')!) }
						'webhooks' {
							if item !is []toml.Any { return error('expected [[studio.webhooks]]') }
							for hook in item {
								if hook !is map[string]toml.Any { return error('invalid webhook') }
								name := config_string(hook.as_map()['database'] or { return error('missing webhook database') }, 'database')!
								if !pollymeta.valid_database_name(name) || config.studio.webhooks.any(it.database == name) { return error('invalid or duplicate webhook database') }
								config.studio.webhooks << HookConfig{name, config_string(hook.as_map()['url'] or { return error('missing webhook URL') }, 'url')!, config_string(hook.as_map()['secret_env'] or { return error('missing webhook secret') }, 'secret_env')!}
							}
						}
						'webhook_url' { config.studio.webhook_url = config_string(item, 'studio.webhook_url')! }
						'webhook_secret_env' { config.studio.webhook_secret_env = config_string(item, 'studio.webhook_secret_env')! }
						'port' {
							if (item !is int && item !is i64) || item.i64() < 1 || item.i64() > 65535 { return error('invalid studio.port') }
							config.studio.port = int(item.i64())
						}
						else { return error('unknown studio field ${key}') }
					}
				}
				if config.studio.state_dir == '' { return error('studio requires state_dir') }
			}
			'http_addr' { config.http_addr = config_string(value, field)! }
			'trust_local' {
				if value is bool {
					config.trust_local = value
				} else {
					return error('trust_local must be a boolean')
				}
			}
			'databases' { return error('top-level databases is unsupported. Register repositories in Meta with pollyd attach') }
			's3' { config.s3 = read_s3_config(value, base)! }
			'blob_store' { config.blob_store = read_blob_store_config(value, base)! }
			's3_api' { config.s3_api = read_s3_api_config(value, base)! }
			else { return error('unknown field ${field}') }
		}
	}
	return config
}

fn config_string(value toml.Any, field string) !string {
	if value is string {
		return value.clone()
	}
	return error('${field} must be a string')
}

fn read_s3_config(value toml.Any, base string) !S3Options {
	if value !is map[string]toml.Any {
		return error('s3 must be a table')
	}
	mut s3 := S3Options{}
	for field, item in value {
		match field {
			'uri' { s3.uri = config_string(item, 's3.uri')! }
			'endpoint' { s3.endpoint = config_string(item, 's3.endpoint')! }
			'region' { s3.region = config_string(item, 's3.region')! }
			'peer_config' {
				s3.peer_config = resolve_daemon_path(base, config_string(item, 's3.peer_config')!)
			}
			'peer_name' { s3.peer_name = config_string(item, 's3.peer_name')! }
			'cache_dir' {
				s3.cache_dir = resolve_daemon_path(base, config_string(item, 's3.cache_dir')!)
			}
			'databases' {
				match item {
					string {
						if item != '*' {
							return error('s3.databases must be a database name array or "*"')
						}
						s3.selector = ['*']
					}
					[]toml.Any {
						for entry in item {
							s3.selector << config_string(entry, 's3.databases entry')!
						}
					}
					else { return error('s3.databases must be a database name array or "*"') }
				}
			}
			else { return error('unknown s3 field ${field}') }
		}
	}
	return s3
}

fn resolve_daemon_path(base string, path string) string {
	if path == '' || os.is_abs_path(path) {
		return path
	}
	return os.abs_path(os.join_path(base, path))
}

fn (mut s3 S3Options) validate() ! {
	if s3.peer_config != '' || s3.peer_name != '' {
		if s3.peer_config == '' || s3.peer_name == '' || s3.selector.len == 0 {
			return error('Polly-Link S3 sync requires s3.peer_config, s3.peer_name and S3 databases')
		}
		s3.peer_sync = pollylink.read_s3_sync_config(s3.peer_config)!
		local := s3.peer_sync.repositories[s3.peer_name] or { return error('s3.peer_name is not in the peer config') }
		if !s3.selects(local.database) {
			return error('Polly-Link peer database must be selected for S3')
		}
	}
	if s3.selector.len == 0 {
		return
	}
	mut names := map[string]bool{}
	for index, entry in s3.selector {
		name := entry.trim_space()
		s3.selector[index] = name
		if name == '*' {
			if s3.selector.len != 1 {
				return error('S3 wildcard cannot be combined with database names')
			}
		} else if !pollymeta.valid_database_name(name) {
			return error('invalid S3 database name: "${name}"')
		}
		if name in names {
			return error('duplicate S3 database name: ${name}')
		}
		names[name] = true
	}
	storage.parse_s3_location(s3.uri)!
	if s3.region.trim_space() == '' || s3.cache_dir == '' {
		return error('S3 storage requires a region and a cache directory')
	}
}

fn (s3 S3Options) selects(name string) bool {
	return s3.selector == ['*'] || name in s3.selector
}

fn validate_database_mounts(databases []NamedDatabase, s3 S3Options) ! {
	mut names := map[string]bool{}
	for database in databases {
		if database.name in names {
			return error('duplicate database name: ${database.name}')
		}
		names[database.name] = true
		if s3.selector != ['*'] && s3.selects(database.name) && database.engine != .pollytree {
			return error('S3 database ${database.name} must use the pollytree engine')
		}
		if database.location == '' && database.engine != .memory
			&& !(database.engine == .pollytree && s3.selects(database.name)) {
			return error('database ${database.name} requires a path')
		}
	}
}

struct S3ApiOptions {
mut:
	addr          string
	region        string = 'us-east-1'
	access_key_id string
	secret_env    string = 'POLLY_S3_API_SECRET'
	credentials_file string
	multipart_ttl_seconds i64 = 86400
	multipart_gc_interval_seconds i64 = 300
	user          string
	databases     []string
}

fn read_s3_api_config(value toml.Any, base string) !S3ApiOptions {
	if value !is map[string]toml.Any {
		return error('s3_api must be a table')
	}
	mut api := S3ApiOptions{}
	for field, item in value {
		match field {
			'addr' { api.addr = config_string(item, 's3_api.addr')! }
			'region' { api.region = config_string(item, 's3_api.region')! }
			'access_key_id' { api.access_key_id = config_string(item, 's3_api.access_key_id')! }
			'secret_env' { api.secret_env = config_string(item, 's3_api.secret_env')! }
			'user' { api.user = config_string(item, 's3_api.user')! }
			'credentials_file' {
				api.credentials_file = resolve_daemon_path(base, config_string(item, 's3_api.credentials_file')!)
			}
			'multipart_ttl_seconds', 'multipart_gc_interval_seconds' {
				if item !is int && item !is i64 {
					return error('s3_api.${field} must be a positive integer')
				}
				seconds := item.i64()
				if seconds < 1 || seconds > 31536000 {
					return error('s3_api.${field} must be between 1 and 31536000')
				}
				if field == 'multipart_ttl_seconds' {
					api.multipart_ttl_seconds = seconds
				} else {
					api.multipart_gc_interval_seconds = seconds
				}
			}
			'databases' {
				if item is []toml.Any {
					for entry in item {
						api.databases << config_string(entry, 's3_api.databases entry')!
					}
				} else if item is string && item == '*' {
					api.databases = ['*']
				} else {
					return error('s3_api.databases must be a database name array or "*"')
				}
			}
			else { return error('unknown s3_api field ${field}') }
		}
	}

	if api.addr == '' || api.region == '' || api.databases.len == 0 {
		return error('s3_api requires addr, region and databases')
	}
	if api.credentials_file == '' {
		if api.access_key_id == '' || api.secret_env == '' || api.user == '' {
			return error('s3_api requires credentials_file or access_key_id, secret_env and user')
		}
	} else if api.access_key_id != '' || api.user != '' {
		return error('s3_api.credentials_file is mutually exclusive with access_key_id and user')
	}
	if api.databases != ['*'] && api.databases.any(!pollymeta.valid_database_name(it)) {
		return error('invalid database name in s3_api.databases')
	}
	return api
}
