module main

import crypto.rand
import json2
import net.http
import os
import pollyhub
import time

struct HookConfig {
	database string
	url string
	secret_env string
}

struct StudioBridge {
mut:
	database           string
	state_dir          string
	port               int = 19874
	webhook_url        string
	webhooks []HookConfig
	webhook_secret_env string
}

struct StudioTicket {
	oid string
	database string
	user     string
	identity string
	action   string
	id       string
	query    string
	body     string
	expires  i64
}

fn pull_access(method http.Method, parts []string) !HubHttpAccess {
	if parts.len == 5 {
		if method == .get { return HubHttpAccess{ operation: 'pr_list' } }
		if method == .post { return HubHttpAccess{ operation: 'pr_create' } }
	}
	if parts.len >= 6 && parts[5].len >= 8 && parts[5].len <= 64 && parts[5].bytes().all((it >= `0` && it <= `9`) || (it >= `a` && it <= `f`)) {
		if parts.len == 6 && method == .get { return HubHttpAccess{ operation: 'pr_show' } }
		if parts.len == 7 {
			if parts[6] in ['reviews', 'comments'] && method in [.get, .post] {
				operation := if method == .get { 'pr_read_' } else { 'pr_write_' }
				return HubHttpAccess{ operation: operation + parts[6] }
			}
			if method == .get && parts[6] == 'files' {
				return HubHttpAccess{ operation: 'pr_diff' }
			}
			if method == .put && parts[6] == 'merge' {
				return HubHttpAccess{ operation: 'pr_merge', role: .admin, head: .merge, branch: 'main' }
			}
		}
	}
	return error('invalid pull request route')
}

// Pass only a random, single-use handle over loopback. The private Studio
// directory binds the authenticated actor, exact operation and payload.
fn (bridge StudioBridge) forward_pull(name string, oid i64, user pollyhub.User, action string, parts []string, req http.Request) !http.Response {
	if req.data.len > 32768 || req.url.len > 8192 {
		return hub_http_response(.bad_request, 'Pull request too large')
	}
	ticket := StudioTicket{
		database: name
		oid: oid.str()
		user:     user.name
		identity: user.pg_oid.str()
		action:   action
		id:       if parts.len > 5 { parts[5] } else { '' }
		query:    if req.url.contains('?') { req.url.all_after('?') } else { '' }
		body:     req.data
		expires:  time.now().unix() + 20
	}
	key := rand.bytes(32)!.hex()
	dir := os.join_path(bridge.state_dir, 'pr-tickets')
	if !os.is_dir(bridge.state_dir) { return error('Missing Studio state directory') }
	os.mkdir_all(dir, mode: 0o700)!
	$if !windows {
		info := os.stat(dir)!
		if info.mode & 0o077 != 0 { return error('Studio ticket directory must be private') }
	}
	path := os.join_path(dir, key + '.json')
	os.write_file(path, json2.encode(ticket))!
	defer { os.rm(path) or {} }
	result := http.fetch(
		method:         .post
		url:            'http://127.0.0.1:${bridge.port}/internal/pulls'
		data:           key
		allow_redirect: false
	)!
	if result.status_code !in [200, 201, 400, 403, 404, 409, 422, 503] {
		return error('Unexpected Studio response')
	}
	mut response := http.new_response(
		status: http.status_from_int(result.status_code)
		body:   result.body
	)
	response.header = http.new_header(key: .content_type, value: 'application/json')
	response.header.add(.cache_control, 'no-store')
	return response
}
