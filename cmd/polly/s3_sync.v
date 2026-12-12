module main

import json2
import os
import storage
import toml

struct S3SyncRepositoryConfig {
mut:
	uri                   string
	region                string
	database              string
	credential_env_prefix string
	endpoint              string
}

struct S3SyncRoute {
mut:
	source                     string
	source_branch              string
	target                     string
	target_branch              string
	allow_create_target_branch bool
}

struct S3SyncConfig {
	repositories map[string]S3SyncRepositoryConfig
	routes       map[string]S3SyncRoute
}

struct S3SyncCommandResult {
	route     string
	operation string
	result    storage.S3BranchSyncResult
}

fn s3_sync_table(value toml.Any, name string) !map[string]toml.Any {
	if value is map[string]toml.Any {
		return value.as_map()
	}
	return error('${name} must be a TOML table')
}

fn s3_sync_string(value toml.Any, field string) !string {
	if value is string && value != '' {
		return value.clone()
	}
	return error('${field} must be a non-empty string')
}

fn parse_s3_sync_repository(name string, value toml.Any) !S3SyncRepositoryConfig {
	mut repository := S3SyncRepositoryConfig{}
	for key, entry in s3_sync_table(value, name)! {
		field := 'repositories.${name}.${key}'
		match key {
			'uri' { repository.uri = s3_sync_string(entry, field)! }
			'region' { repository.region = s3_sync_string(entry, field)! }
			'database' { repository.database = s3_sync_string(entry, field)! }
			'credential_env_prefix' {
				repository.credential_env_prefix = s3_sync_string(entry, field)!
			}
			'endpoint' { repository.endpoint = s3_sync_string(entry, field)! }
			else { return error('unknown S3 sync field ${field}') }
		}
	}
	storage.parse_s3_location(repository.uri)!
	if repository.region == '' {
		return error('repositories.${name}.region is required')
	}
	db := repository.database
	if db.len == 0 || db.len > 63 || db == 'postgres'
		|| !db.bytes().all(it.is_alnum() || it in [`-`, `_`]) {
		return error('invalid S3 sync database in repositories.${name}')
	}
	prefix := repository.credential_env_prefix
	if prefix == '' || prefix[0].is_digit() || !prefix.bytes().all(it.is_alnum() || it == `_`) {
		return error('invalid credential_env_prefix in repositories.${name}')
	}
	return repository
}

fn parse_s3_sync_route(name string, value toml.Any) !S3SyncRoute {
	mut route := S3SyncRoute{}
	for key, entry in s3_sync_table(value, name)! {
		field := 'routes.${name}.${key}'
		match key {
			'source' { route.source = s3_sync_string(entry, field)! }
			'source_branch' { route.source_branch = s3_sync_string(entry, field)! }
			'target' { route.target = s3_sync_string(entry, field)! }
			'target_branch' { route.target_branch = s3_sync_string(entry, field)! }
			'allow_create_target_branch' {
				if entry !is bool {
					return error('${field} must be a boolean')
				}
				route.allow_create_target_branch = entry
			}
			else { return error('unknown S3 sync field ${field}') }
		}
	}
	if !storage.valid_branch_name(route.source_branch) || !storage.valid_branch_name(route.target_branch) {
		return error('routes.${name} requires valid source and target branches')
	}
	return route
}

fn (repository S3SyncRepositoryConfig) namespace() !string {
	location := storage.parse_s3_location(repository.uri)!
	origin := repository.endpoint.to_lower().trim_right('/').replace('://localhost', '://127.0.0.1').replace('://[::1]', '://127.0.0.1')
	// An AWS bucket name is independent of the configured region within its partition.
	endpoint := if origin == '' {
		if repository.region.starts_with('cn-') { 'aws-cn' } else { 'aws' }
	} else {
		origin
	}
	return '${endpoint}/${location.bucket}/${location.prefix}'
}

fn read_s3_sync_config(path string) !S3SyncConfig {
	doc := toml.parse_file(path)!
	root := toml.ast_to_any(doc.ast.table).as_map()
	for key in root.keys() {
		if key !in ['version', 'repositories', 'routes'] {
			return error('unknown S3 sync field ${key}')
		}
	}
	version := root['version'] or { return error('S3 sync config version is required') }
	if (version !is int && version !is i64) || version.i64() != 1 {
		return error('unsupported S3 sync config version')
	}
	mut repositories := map[string]S3SyncRepositoryConfig{}
	repositories_table := root['repositories'] or { return error('repositories table is required') }
	for name, value in s3_sync_table(repositories_table, 'repositories')! {
		repositories[name] = parse_s3_sync_repository(name, value)!
	}
	mut routes := map[string]S3SyncRoute{}
	mut directions := map[string]bool{}
	routes_table := root['routes'] or { return error('routes table is required') }
	for name, value in s3_sync_table(routes_table, 'routes')! {
		route := parse_s3_sync_route(name, value)!
		source := repositories[route.source] or { return error('undefined source repository ${route.source}') }
		target := repositories[route.target] or { return error('undefined target repository ${route.target}') }
		from := source.namespace()!
		into := target.namespace()!
		if from == into {
			return error('S3 sync source and target need distinct bucket prefixes')
		}
		from_id := '${from}\x00${source.database}'
		into_id := '${into}\x00${target.database}'
		if '${into_id}\x00${from_id}' in directions {
			return error('S3 sync routes must be one-way between a pair of repositories')
		}
		directions['${from_id}\x00${into_id}'] = true
		routes[name] = route
	}
	if routes.len == 0 {
		return error('S3 sync config requires a route')
	}
	return S3SyncConfig{ repositories: repositories, routes: routes }
}

fn (repository S3SyncRepositoryConfig) object_store() !storage.AwsS3Store {
	prefix := repository.credential_env_prefix
	return storage.AwsS3Store.new(repository.uri, repository.region, storage.AwsS3Credentials{
		access_key_id:     os.getenv('${prefix}_AWS_ACCESS_KEY_ID')
		secret_access_key: os.getenv('${prefix}_AWS_SECRET_ACCESS_KEY')
		session_token:     os.getenv('${prefix}_AWS_SESSION_TOKEN')
	}, repository.endpoint)
}

fn (cli PollyDbCli) run_s3_branch_sync(operation string) ! {
	mut flags := map[string]string{}
	for i := 1; i < cli.args.len; i += 2 {
		flag := cli.args[i]
		if flag !in ['--config', '--route'] || flag in flags || i + 1 == cli.args.len
			|| cli.args[i + 1] == '' || cli.args[i + 1].starts_with('--') {
			return error('S3 sync requires --config PATH and --route NAME')
		}
		flags[flag] = cli.args[i + 1]
	}
	if flags.len != 2 {
		return error('S3 sync requires --config PATH and --route NAME')
	}
	config := read_s3_sync_config(flags['--config'])!
	name := flags['--route']
	route := config.routes[name] or { return error('unknown S3 sync route ${name}') }
	source := config.repositories[route.source]
	target := config.repositories[route.target]
	mut source_store := source.object_store()!
	mut target_store := target.object_store()!
	result := storage.sync_s3_branch(mut source_store, mut target_store, storage.S3BranchSyncOptions{
		source_database:     source.database
		target_database:     target.database
		source_branch:       route.source_branch
		target_branch:       route.target_branch
		allow_create_target: route.allow_create_target_branch
	}) or {
		if err.code() > 0 {
			return error_with_code('S3 sync ${name} [${err.code()}]: ${err.msg()}', err.code())
		}
		return err
	}
	if cli.json_output {
		println(json2.encode(S3SyncCommandResult{ route: name, operation: operation, result: result }))
		return
	}
	println(cli_render_fields('S3 Sync ${operation}', [
		CliField{'route', name},
		CliField{'status', result.status},
		CliField{'source_commit', result.source_commit},
		CliField{'target_before', result.target_before},
		CliField{'target_after', result.target_after},
		CliField{'nodes_copied', result.nodes_copied.str()},
		CliField{'commits_copied', result.commits_copied.str()},
	]))
}
