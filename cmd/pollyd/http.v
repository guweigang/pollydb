module main

import net
import net.http
import net.urllib
import pollymeta
import storage
import sync

struct RepositoryEndpoint {
	root_dir       string
	default_branch string
}

struct RepositoryHttpHandler {
	studio         StudioBridge
	managed_dir    string
	request_gate   ?&sync.RwMutex
	root_dir       string
	default_branch string
	repositories   map[string]RepositoryEndpoint
	registry       ?pollymeta.Registry
	security       ?pollymeta.Registry
	single_entry   ?pollymeta.Database
	entries        map[string]pollymeta.Database
	s3_config      S3Options
}

fn (handler RepositoryHttpHandler) handle(req http.Request) http.Response {
	// PUSH waits for a remote PULL, which calls back to read from this server.
	if req.method == .post && req.url.ends_with('/v1/sync/s3/push') {
		return handler.dispatch(req)
	}
	if mut gate := handler.request_gate {
		gate.rlock()
		defer { gate.runlock() }
		return handler.dispatch(req)
	}
	return handler.dispatch(req)
}

fn (handler RepositoryHttpHandler) dispatch(req http.Request) http.Response {
	if security := handler.security {
		return handler.handle_secured(security, req)
	}
	path := req.url.all_before('?')
	if req.method == .get && path == '/debug/memory' {
		return debug_memory_http_response(req)
	}
	if handler.repositories.len > 0 || handler.registry != none {
		if req.method == .get && path == '/' {
			mut resp := http.new_response(
				status: .ok
				body:   '{"service":"pollyd","status":"ok","health":"/health","repos":"/repos/pollytree/{database}"}'
			)
			resp.header = http.new_header(key: .content_type, value: 'application/json')
			return resp
		}
		if req.method == .get && path == '/health' {
			return http.new_response(status: .ok, body: '{"status":"ok"}')
		}
		parts := path.split('/')
		if parts.len >= 4 && parts[1] == 'repos' {
			if name := urllib.path_unescape(parts[3]) {
				endpoint, found := handler.repository_endpoint(name) or {
					return http.new_response(
						status: .service_unavailable
						body:   '{"message":"Meta unavailable"}'
					)
				}
				if found {
					return storage.handle_mounted_github_repository_request(endpoint.root_dir,
						endpoint.default_branch, name, req)
				}
			}
		}
		mut response := http.new_response(status: .not_found, body: '{"message":"Not Found"}')
		response.header = http.new_header(key: .content_type, value: 'application/json')
		return response
	}
	if req.url.starts_with('/repos/') {
		return storage.handle_github_repository_request(handler.root_dir, handler.default_branch, req)
	}
	return storage.handle_pollylink_sidecar_request(handler.root_dir, handler.default_branch, req)
}

fn (handler RepositoryHttpHandler) repository_endpoint(name string) !(RepositoryEndpoint, bool) {
	if registry := handler.registry {
		databases := registry.connectable_databases()!
		entry := databases[name] or { return RepositoryEndpoint{}, false }
		if entry.engine != 'pollytree' || entry.is_s3() || handler.s3_config.selects(name) {
			return RepositoryEndpoint{}, false
		}
		return RepositoryEndpoint{
			root_dir:       entry.location
			default_branch: detect_default_branch(entry.location)
		}, true
	}
	endpoint := handler.repositories[name] or {
		entry := studio_database(handler.security or { return RepositoryEndpoint{}, false }, handler.managed_dir, name) or { return RepositoryEndpoint{}, false }
		return RepositoryEndpoint{root_dir:entry.location, default_branch:detect_default_branch(entry.location)}, true
	}
	return endpoint, true
}

fn debug_memory_http_response(req http.Request) http.Response {
	query := if req.url.contains('?') { req.url.all_after('?') } else { '' }
	trigger_gc := query.split('&').any(it == 'gc=1' || it == 'gc=true')
	mut resp := http.new_response(status: .ok, body: collect_memory_diagnostics(trigger_gc))
	resp.header = http.new_header(key: .content_type, value: 'application/json')
	resp.header.add(.cache_control, 'no-store')
	return resp
}

fn http_worker_count() int {
	return env_int_bounded('POLLYD_HTTP_WORKERS', 2, 1, 32)
}

fn start_repository_http(root_dir string, default_branch string, addr string) ! {
	start_http(RepositoryHttpHandler{ root_dir: root_dir, default_branch: default_branch }, addr)!
}

fn start_http(handler RepositoryHttpHandler, addr string) ! {
	if addr in ['', 'off', 'none', 'disabled'] {
		return
	}
	if handler.security == none && !addr.starts_with('127.0.0.1:') && !addr.starts_with('[::1]:') {
		return error('trusted local HTTP requires a loopback address')
	}
	listener := net.listen_tcp(.ip, addr) or {
		return error('PollyLink HTTP listen failed on ${addr}: ${err}')
	}
	mut server := &http.Server{
		listener:   listener
		handler:    handler
		worker_num: http_worker_count()
	}
	start_studio_hook(handler)!
	if handler.studio.state_dir != '' {
		if registry := handler.security {
			storage.enable_main_events(registry.root)
			spawn handler.studio.review_events()
		}
	}
	spawn server.listen_and_serve()
}
