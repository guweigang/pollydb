module main

import json2
import net.http
import net.urllib
import pollyhub
import pollymeta
import storage
import time

struct HubHttpBody {
	repo_name       string
	ref             string
	exchange        HubHttpExchange
	base            string
	head            string
	expected_source string
	expected_target string
	commit_message  string
}

struct HubHttpExchange {
	session HubHttpSyncSession
}

struct HubHttpSyncSession {
	request_branch_name string
}

struct HubHttpAccess {
	operation string
	role      pollyhub.RepoRole
	head      pollyhub.HeadAccess
	branch    string
}

fn hub_http_response(status http.Status, message string) http.Response {
	mut response := http.new_response(status: status, body: json2.encode({
		'message': message
	}))
	response.header = http.new_header(key: .content_type, value: 'application/json')
	return response
}

fn (handler RepositoryHttpHandler) handle_secured(registry pollymeta.Registry, req http.Request) http.Response {
	path := req.url.all_before('?')
	if req.method == .get && path == '/' {
		mut resp := http.new_response(
			status: .ok
			body:   '{"service":"pollyd","status":"ok","auth":"required","health":"/health","repos":"/repos/pollytree/{database}"}'
		)
		resp.header = http.new_header(key: .content_type, value: 'application/json')
		return resp
	}
	if req.method == .get && path == '/health' {
		return hub_http_response(.ok, 'ok')
	}
	if req.method == .get && path == '/debug/memory' {
		state := registry.read_security() or { return hub_http_response(.service_unavailable, 'authorization unavailable') }
		authorization := req.header.get(.authorization) or { '' }
		user := state.authenticate_token(pollyhub.extract_bearer_token(authorization)) or {
			return hub_http_response(.unauthorized, 'invalid bearer token')
		}
		if !user.sysadmin {
			return hub_http_response(.forbidden, 'system administrator privileges are required')
		}
		return debug_memory_http_response(req)
	}
	parts := path.split('/')
	mut routed := req
	mut name := ''
	mut database := pollymeta.Database{}
	mut sidecar := false
	if parts.len >= 4 && parts[1] == 'repos' && parts[2] == 'pollytree' {
		name = urllib.path_unescape(parts[3]) or { return hub_http_response(.not_found, 'unknown repository') }
		if single := handler.single_entry {
			repo_name := os_repository_name(single.location)
			if name != repo_name && name != single.connection_name {
				return hub_http_response(.not_found, 'unknown repository')
			}
			database = single
		} else if mounted := handler.entries[name] {
			database = mounted
		} else if handler.managed_dir != '' {
			database = studio_database(registry, handler.managed_dir, name) or { return hub_http_response(.not_found, 'unknown repository') }
		} else if handler.registry != none {
			database = hub_database(registry, name) or { return hub_http_response(.not_found, 'unknown repository') }
		} else {
			return hub_http_response(.not_found, 'unknown repository')
		}
		if parts.len > 5 && parts[4] == 'v1' {
			sidecar = true
			routed.url = '/' + parts[4..].join('/')
			query := if req.url.contains('?') { req.url.all_after('?') } else { '' }
			if query != '' {
				routed.url += '?' + query
			}
		}
	} else if single := handler.single_entry {
		database = single
		sidecar = true
	} else {
		return hub_http_response(.not_found, 'unknown repository')
	}
	s3 := database.is_s3() || handler.s3_config.selects(name)
	if database.engine != 'pollytree' || (s3 && (!sidecar || handler.s3_config.peer_name == ''
		|| req.method != .post || routed.url !in ['/v1/sync/s3/read', '/v1/sync/s3/push', '/v1/sync/s3/pull'])) {
		return hub_http_response(.not_found, 'unknown repository')
	}
	state := registry.read_security() or { return hub_http_response(.service_unavailable, 'authorization unavailable') }
	authorization := req.header.get(.authorization) or { '' }
	// Anonymous discovery is limited to explicitly published metadata.
	// All subresources still require their existing repository grants.
	if authorization == '' && req.method == .get && !sidecar && parts.len == 4 && !s3 {
		if profile := registry.public_profile(database, name) {
			mut resp := http.new_response(status: .ok, body: json2.encode({
				'name': name
				'full_name': 'pollytree/' + name
				'owner': profile.owner
				'visibility': profile.visibility
				'description': profile.description
				'license': profile.license
				'default_branch': 'main'
			}))
			resp.header = http.new_header(key: .content_type, value: 'application/json')
			resp.header.add(.cache_control, 'no-store')
			return resp
		}
		return hub_http_response(.not_found, 'unknown repository')
	}
	user := state.authenticate_token(pollyhub.extract_bearer_token(authorization)) or {
		audit_hub(registry, '', database.id, '', 'authenticate', 'http', false) or { return hub_http_response(.service_unavailable, 'could not persist authorization audit event') }
		return hub_http_response(.unauthorized, 'invalid bearer token')
	}
	if s3 {
		return handler.handle_s3_peer(registry, state, user, database, name, routed)
	}
	pull := !sidecar && parts.len >= 5 && parts[4] == 'pulls'
	if pull && handler.studio.state_dir == '' {
		return hub_http_response(.not_found, 'Pull requests are not configured for this database')
	}
	body := if !pull && req.method != .get {
		json2.decode[HubHttpBody](req.data) or { return hub_http_response(.bad_request, 'invalid request body') }
	} else {
		HubHttpBody{}
	}
	check := http_repository_access(routed, parts, sidecar, body) or {
		audit_hub(registry, user.name, database.id, '', 'invalid_request', 'http', false) or { return hub_http_response(.service_unavailable, 'could not persist authorization audit event') }
		return hub_http_response(.forbidden, err.msg())
	}
	state.authorize(user, database.id, check.role) or {
		audit_hub(registry, user.name, database.id, check.branch, check.operation, 'http', false) or { return hub_http_response(.service_unavailable, 'could not persist authorization audit event') }
		return hub_http_response(.forbidden, err.msg())
	}
	authorize_branch_head(state, user.name, database.id, check.branch, check.head) or {
		audit_hub(registry, user.name, database.id, check.branch, check.operation, 'http', false) or { return hub_http_response(.service_unavailable, 'could not persist authorization audit event') }
		return hub_http_response(.forbidden, err.msg())
	}
	default_branch := detect_default_branch(database.location)
	response := if pull {
		handler.studio.forward_pull(name, database.pg_oid, user, check.operation, parts, req) or {
			hub_http_response(.service_unavailable, 'Studio unavailable')
		}
	} else if check.operation == 'merge_branch' {
		hub_http_merge(database, user, body, default_branch)
	} else {
		storage.handle_authorized_repository_http(database.location, default_branch, name, user.name, state.branch_modes(database.id), routed, sidecar)
	}
	audit_hub(registry, user.name, database.id, check.branch, check.operation, 'http', response.status_code < 400) or { return hub_http_response(.service_unavailable, 'could not persist authorization audit event') }
	return response
}

fn os_repository_name(path string) string {
	return path.replace('\\', '/').all_after_last('/')
}

fn http_repository_access(req http.Request, parts []string, sidecar bool, body HubHttpBody) !HubHttpAccess {
	if sidecar {
		url := urllib.parse(req.url)!
		for repo in url.query().get_all('repo') {
			if repo !in ['', '.'] {
				return error('the URL identifies the repository')
			}
		}
		if body.repo_name !in ['', '.'] {
			return error('the URL identifies the repository')
		}
		if req.method == .post {
			if url.path == '/v1/sync/apply' && body.exchange.session.request_branch_name != '' {
				return HubHttpAccess{ operation: 'push_branch', role: .admin, head: .direct, branch: body.exchange.session.request_branch_name }
			}
			if url.path in ['/v1/sync/offer', '/v1/sync/missing', '/v1/sync/exchange',
				'/v1/sync/exchange-full'] {
				return HubHttpAccess{ operation: 'sync_read', role: .admin }
			}
			return error('repository HTTP operation unavailable')
		}
		if req.method == .get && url.path in ['/v1/repo', '/v1/branches', '/v1/branch-status',
			'/v1/branch-log'] {
			return HubHttpAccess{ operation: 'repository_read' }
		}
		return error('repository HTTP operation unavailable')
	}
	if parts.len >= 5 && parts[4] == 'pulls' {
		return pull_access(req.method, parts)
	}
	if req.method == .get {
		return HubHttpAccess{ operation: 'repository_read' }
	}
	if req.method == .post && parts.len == 5 && parts[4] == 'merges' && body.base != '' && body.head != '' {
		return HubHttpAccess{ operation: 'merge_branch', role: .writer, head: .merge, branch: body.base }
	}
	if req.method == .post && parts.len == 6 && parts[4..] == ['git', 'refs'] && body.ref.starts_with('refs/heads/') {
		return HubHttpAccess{ operation: 'create_branch', role: .writer, head: .direct, branch: body.ref['refs/heads/'.len..] }
	}
	if req.method == .patch && parts.len >= 8 && parts[4..7] == ['git', 'refs', 'heads'] {
		return HubHttpAccess{ operation: 'update_branch', role: .admin, head: .direct, branch: urllib.path_unescape(parts[7..].join('/'))! }
	}
	return error('repository HTTP operation unavailable')
}

fn hub_http_merge(database pollymeta.Database, user pollyhub.User, body HubHttpBody, default_branch string) http.Response {
	if !hub_commit_id(body.expected_source) || !hub_commit_id(body.expected_target) || body.base == body.head {
		return hub_http_response(.bad_request, 'merge requires distinct branches and both expected commit IDs')
	}
	mut db := storage.open_database(database.location, default_branch) or {
		return hub_http_response(.service_unavailable, 'repository unavailable')
	}
	defer { db.close_without_checkpoint() }
	result := db.merge_branch_heads(storage.Branch{ name: body.base, commit_cid: body.expected_target },
		storage.Branch{ name: body.head, commit_cid: body.expected_source },
		.reject, storage.ChunkConfig.default(), storage.CommitMeta{
			author:    user.name
			message:   if body.commit_message == '' {
				'merge ${body.head} into ${body.base}'
			} else {
				body.commit_message
			}
			timestamp: time.utc().unix()
		}) or {
		return hub_http_response(.conflict, err.msg())
	}
	mut response := http.new_response(
		status: .created
		body:   json2.encode({
			'sha': result.branch.commit_cid
		})
	)
	response.header = http.new_header(key: .content_type, value: 'application/json')
	return response
}

fn hub_commit_id(s string) bool {
	return s.len == 64 && s.bytes().all((it >= `0` && it <= `9`) || (it >= `a` && it <= `f`))
}
