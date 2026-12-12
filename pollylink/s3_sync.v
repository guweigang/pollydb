module pollylink

import crypto.sha256
import json2
import net.http
import net.urllib
import os
import storage
import toml

pub struct S3SyncPeer {
pub mut:
	url       string
	database  string
	token_env string
}

pub struct S3SyncRoute {
pub mut:
	source                     string
	source_branch              string
	target                     string
	target_branch              string
	allow_create_target_branch bool
}

pub struct S3SyncConfig {
pub:
	repositories map[string]S3SyncPeer
	routes       map[string]S3SyncRoute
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

fn parse_s3_sync_repository(name string, value toml.Any) !S3SyncPeer {
	mut repository := S3SyncPeer{}
	for key, entry in s3_sync_table(value, name)! {
		field := 'repositories.${name}.${key}'
		match key {
			'url' { repository.url = s3_sync_string(entry, field)!.trim_right('/') }
			'database' { repository.database = s3_sync_string(entry, field)! }
			'token_env' { repository.token_env = s3_sync_string(entry, field)! }
			else { return error('unknown S3 sync field ${field}') }
		}
	}
	url := urllib.parse(repository.url)!
	if url.hostname() == '' || repository.url.contains_any('@?#')
		|| url.path !in ['', '/'] || (url.scheme != 'https'
		&& !(url.scheme == 'http' && url.hostname() in ['localhost', '127.0.0.1', '::1'])) {
		return error('S3 sync peer requires HTTPS or loopback HTTP in repositories.${name}')
	}
	db := repository.database
	if db.len == 0 || db.len > 63 || db == 'postgres'
		|| !db.bytes().all(it.is_alnum() || it in [`-`, `_`]) {
		return error('invalid S3 sync database in repositories.${name}')
	}
	prefix := repository.token_env
	if prefix == '' || prefix[0].is_digit() || !prefix.bytes().all(it.is_alnum() || it == `_`) {
		return error('invalid token_env in repositories.${name}')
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

pub fn read_s3_sync_config(path string) !S3SyncConfig {
	doc := toml.parse_file(path)!
	root := toml.ast_to_any(doc.ast.table).as_map()
	for key in root.keys() {
		if key !in ['version', 'repositories', 'routes'] {
			return error('unknown S3 sync field ${key}')
		}
	}
	version := root['version'] or { return error('S3 sync config version is required') }
	if (version !is int && version !is i64) || version.i64() != 2 {
		return error('unsupported S3 sync config version')
	}
	mut repositories := map[string]S3SyncPeer{}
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
		from_id := '${source.url.to_lower()}\x00${source.database}'
		into_id := '${target.url.to_lower()}\x00${target.database}'
		if from_id == into_id {
			return error('S3 sync source and target must be distinct Polly-Link repositories')
		}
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

// Only public route fields are fingerprinted, so token names and values can differ.
pub fn (config S3SyncConfig) route_digest(name string) string {
	route := config.routes[name]
	source := config.repositories[route.source]
	target := config.repositories[route.target]
	return sha256.hexhash(json2.encode([name, source.url, source.database, route.source_branch,
		target.url, target.database, route.target_branch, route.allow_create_target_branch.str()]))
}

pub struct S3SyncRequest {
pub:
	route  string
	digest string
	key    string
}

pub struct S3SyncError {
pub:
	message string
	code    int
}

fn (peer S3SyncPeer) s3_request(operation string, payload S3SyncRequest) !http.Response {
	token := os.getenv(peer.token_env)
	if token == '' || token.contains_any('\r\n') {
		return error('missing or invalid Polly-Link token in ${peer.token_env}')
	}
	mut header := http.new_header(key: .authorization, value: 'Bearer ${token}')
	header.add(.content_type, 'application/json')
	return http.fetch(
		url:                      '${peer.url}/repos/pollytree/${urllib.path_escape(peer.database)}/v1/sync/s3/${operation}'
		method:                   .post
		header:                   header
		data:                     json2.encode(payload)
		allow_redirect:           false
		max_retries:              1
		disable_connection_reuse: true
		read_timeout:             120 * 1_000_000_000
		write_timeout:            120 * 1_000_000_000
	)
}

fn s3_peer_error(response http.Response) IError {
	remote := json2.decode[S3SyncError](response.body) or { S3SyncError{} }
	if remote.message == '' {
		return error_with_code('Polly-Link returned HTTP ${response.status_code}', response.status_code)
	}
	return error_with_code(remote.message, if remote.code > 0 {
		remote.code
	} else {
		response.status_code
	})
}

pub fn (peer S3SyncPeer) run_s3_sync(operation string, route string, digest string) !storage.S3BranchSyncResult {
	if operation !in ['push', 'pull'] {
		return error('invalid Polly-Link sync operation')
	}
	response := peer.s3_request(operation, S3SyncRequest{ route: route, digest: digest })!
	if response.status_code != 200 {
		return s3_peer_error(response)
	}
	return json2.decode[storage.S3BranchSyncResult](response.body)
}

pub struct S3PeerReadStore {
pub:
	peer   S3SyncPeer
	route  string
	digest string
}

pub fn (mut store S3PeerReadStore) get(key string, if_none_match string) !storage.S3ObjectRead {
	response := store.peer.s3_request('read', S3SyncRequest{ route: store.route, digest: store.digest, key: key })!
	return match response.status_code {
		200 {
			storage.S3ObjectRead{ status: .found, etag: response.header.get(.etag) or { '' }, data: response.body.bytes() }
		}
		// An absent object is distinguishable from a denied or missing route.
		204 { storage.S3ObjectRead{ status: .missing } }
		else { s3_peer_error(response) }
	}
}

pub fn (mut store S3PeerReadStore) put(key string, data []u8, if_match string) !storage.S3WriteStatus {
	return error('Polly-Link source store is read-only')
}
