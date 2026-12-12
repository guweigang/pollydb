module main

import json2
import net.http
import pollyhub
import pollylink
import pollymeta
import storage

fn s3_peer_failure(err IError) http.Response {
	status := match err.code() {
		400, 40001, 55000 {
			if err.code() == 400 { http.Status.bad_request } else { http.Status.conflict }
		}
		401 { http.Status.unauthorized }
		403 { http.Status.forbidden }
		404 { http.Status.not_found }
		else { http.Status.service_unavailable }
	}
	mut response := http.new_response(
		status: status
		body:   json2.encode(pollylink.S3SyncError{
			message: err.msg()
			code:    err.code()
		})
	)
	response.header = http.new_header(key: .content_type, value: 'application/json')
	return response
}

fn (handler RepositoryHttpHandler) handle_s3_peer(registry pollymeta.Registry, state pollyhub.SecurityState, user pollyhub.User, database pollymeta.Database, name string, req http.Request) http.Response {
	request := json2.decode[pollylink.S3SyncRequest](req.data) or {
		return hub_http_response(.bad_request, 'invalid Polly-Link sync request')
	}
	operation := req.url.all_after_last('/')
	config := handler.s3_config.peer_sync
	route := config.routes[request.route] or { return hub_http_response(.not_found, 'unknown Polly-Link sync route') }
	here := if operation == 'pull' { route.target } else { route.source }
	if here != handler.s3_config.peer_name || config.repositories[here].database != name {
		return hub_http_response(.not_found, 'Polly-Link route is not served by this endpoint')
	}
	if request.digest != config.route_digest(request.route) {
		return hub_http_response(.conflict, 'Polly-Link sync route differs between peers')
	}
	branch := if operation == 'pull' { route.target_branch } else { route.source_branch }
	state.authorize(user, database.id, .admin) or {
		audit_hub(registry, user.name, database.id, branch, 's3_sync_${operation}', 'http', false) or {
			return hub_http_response(.service_unavailable, 'could not persist authorization audit event')
		}
		return hub_http_response(.forbidden, err.msg())
	}
	if operation == 'pull' {
		state.authorize_head(database.id, branch, .direct) or {
			audit_hub(registry, user.name, database.id, branch, 's3_sync_pull', 'http', false) or {
				return hub_http_response(.service_unavailable, 'could not persist authorization audit event')
			}
			return hub_http_response(.forbidden, err.msg())
		}
	}
	response := handler.run_s3_peer_operation(operation, request, route, name) or { s3_peer_failure(err) }
	audit_hub(registry, user.name, database.id, branch, 's3_sync_${operation}', 'http',
		response.status_code < 400) or { return hub_http_response(.service_unavailable, 'could not persist authorization audit event') }
	return response
}

fn (handler RepositoryHttpHandler) run_s3_peer_operation(operation string, request pollylink.S3SyncRequest, route pollylink.S3SyncRoute, database string) !http.Response {
	config := handler.s3_config.peer_sync
	if operation == 'read' {
		mut store := handler.s3_config.object_store()!
		object := storage.read_s3_peer_object(mut store, database, request.key)!
		if object.status == .missing {
			return http.new_response(status: .no_content)
		}
		if object.status != .found {
			return error('unexpected Polly-Link source object response')
		}
		mut response := http.new_response(status: .ok, body: object.data.bytestr())
		response.header = http.new_header(key: .content_type, value: 'application/octet-stream')
		if object.etag != '' {
			response.header.add(.etag, object.etag)
		}
		return response
	}
	if request.key != '' {
		return error_with_code('unexpected Polly-Link object key', 400)
	}
	result := if operation == 'push' {
		config.repositories[route.target].run_s3_sync('pull', request.route, request.digest)!
	} else {
		source := config.repositories[route.source]
		mut peer := pollylink.S3PeerReadStore{ peer: source, route: request.route, digest: request.digest }
		mut store := handler.s3_config.object_store()!
		storage.sync_s3_branch(mut peer, mut store, storage.S3BranchSyncOptions{
			source_database:     source.database
			target_database:     database
			source_branch:       route.source_branch
			target_branch:       route.target_branch
			allow_create_target: route.allow_create_target_branch
		})!
	}
	mut response := http.new_response(status: .ok, body: json2.encode(result))
	response.header = http.new_header(key: .content_type, value: 'application/json')
	return response
}
