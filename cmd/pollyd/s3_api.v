module main

import encoding.hex
import encoding.utf8
import net
import net.http
import net.s3
import net.urllib
import os
import pollyhub
import pollymeta
import storage
import strconv
import sync
import time

const s3_api_xml_ns = 'http://s3.amazonaws.com/doc/2006-03-01/'

struct S3ApiHandler {
	managed_dir string
	config         S3ApiOptions
	backend_config S3Options
	registry       pollymeta.Registry
	entries        map[string]pollymeta.Database
	mounts         map[string]S3Mount
	discover       bool
	secret         string
	gate           ?&sync.RwMutex
}

struct S3ApiLocation {
	branch string
	commit string
	key    string
	stem   string
}

fn start_s3_api(handler S3ApiHandler) ! {
	if handler.config.addr == '' {
		return
	}
	mut secret := ''
	if handler.config.credentials_file == '' {
		secret = os.getenv(handler.config.secret_env)
		if secret == '' {
			return error('missing S3 API secret in ${handler.config.secret_env}')
		}
		handler.registry.read_security()!.active_user(handler.config.user)!
	} else {
		read_s3_api_credentials(handler.config.credentials_file)!
	}
	listener := net.listen_tcp(.ip, handler.config.addr) or {
		return error('S3 API listen failed on ${handler.config.addr}: ${err}')
	}
	running := S3ApiHandler{ ...handler, secret: secret }
	spawn running.serve(listener)
	spawn running.sweep_multipart_uploads()
}

fn (api S3ApiHandler) handle(req http.Request, payload S3ApiPayload, mut transfer S3ApiTransfer) http.Response {
	if mut gate := api.gate {
		path := req.url.trim_right('/')
		if req.method == .delete && path.starts_with('/') && !path[1..].contains_any('/?') {
			gate.@lock()
			defer { gate.unlock() }
			return api.dispatch(req, payload, mut transfer)
		}
		gate.rlock()
		defer { gate.runlock() }
		return api.dispatch(req, payload, mut transfer)
	}
	return api.dispatch(req, payload, mut transfer)
}

fn (api S3ApiHandler) dispatch(req http.Request, payload S3ApiPayload, mut transfer S3ApiTransfer) http.Response {
	mut query := s3_api_query(if req.url.contains('?') { req.url.all_after('?') } else { '' }) or {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid query parameters')
	}
	digest := if payload.path != '' { payload.sha256 } else { s3.sha256_hex(req.data.bytes()) }
	actor := api.authenticate(req, query, digest) or {
		return s3_api_error(req, .forbidden, 'SignatureDoesNotMatch', 'Invalid request signature')
	}
	if 'X-Amz-Algorithm' in query {
		for field in s3_presign_fields {
			query.delete(field)
		}
	}

	state := api.registry.read_security() or {
		return s3_api_error(req, .service_unavailable, 'ServiceUnavailable', 'Authorization unavailable')
	}
	user := state.active_user(actor) or {
		return s3_api_error(req, .forbidden, 'AccessDenied', 'Access denied')
	}
	path := req.url.all_before('?')
	if path == '/' && req.method == .get && query.len == 0 {
		entries := api.bucket_entries() or {
			return s3_api_error(req, .service_unavailable, 'ServiceUnavailable', 'Database registry unavailable')
		}
		return api.list_buckets(entries, state, user)
	}
	if !path.starts_with('/') || path == '/' {
		return s3_api_error(req, .not_implemented, 'NotImplemented', 'Unsupported S3 operation')
	}
	parts := path[1..].split_nth('/', 2)
	mut name := parts[0]
	key := if parts.len == 2 { parts[1] } else { '' }
	// Workbench streams both operations through fixed proxy paths. The
	// destination is part of the already authenticated canonical query.
	if name == 'studio' && key in ['_parts', '_download'] && 'polly-db' in query {
		name = query['polly-db']
		query.delete('polly-db')
	}
	if key == '' && req.method == .put && query.len == 0 {
		return api.create_bucket(req, name, user)
	}
	entries := if api.discover {
		api.registry.connectable_databases() or {
			return s3_api_error(req, .service_unavailable, 'ServiceUnavailable', 'Database registry unavailable')
		}
	} else { api.entries }
	entry := entries[name] or {
		if !api.allows_bucket(name) || api.managed_dir == '' {
			return s3_api_error(req, .not_found, 'NoSuchBucket', 'Bucket does not exist')
		}
		studio_database(api.registry, api.managed_dir, name) or {
			return s3_api_error(req, .not_found, 'NoSuchBucket', 'Bucket does not exist')
		}
	}
	if !api.exposes(name, entry) {
		return s3_api_error(req, .not_found, 'NoSuchBucket', 'Bucket does not exist')
	}
	if key == '' && req.method == .delete && query.len == 0 {
		return api.delete_bucket(req, name, entry, state, user)
	}
	if key == '_storage' && req.method in [.get, .post] {
		state.authorize(user,entry.id,.admin) or {
			return s3_api_error(req,.forbidden,'AccessDenied','Database admin required')
		}
		if entry.is_s3() { return s3_api_error(req,.not_implemented,'NotImplemented','Local repository required') }
		if req.method == .post {
			if query.len != 1 || 'action' !in query || req.data.len != 0 {
				return s3_api_error(req,.bad_request,'InvalidArgument','Expected one storage action')
			}
			storage.control_blobs(entry.location,query['action'],user.sysadmin) or {
				match err.code() {
					400 { return s3_api_error(req,.bad_request,'InvalidArgument','Invalid storage action') }
					403 { return s3_api_error(req,.forbidden,'AccessDenied','System admin required') }
					409 { return s3_api_error(req,.conflict,'Conflict','Storage operation unavailable') }
					else { return s3_api_error(req,.service_unavailable,'ServiceUnavailable','Storage operation failed') }
				}
			}
			return http.new_response(status:.no_content)
		}
		body := storage.blob_status(entry.location,query['offset'].int(),query['history'].int(),user.sysadmin) or {
			if err.code() == 403 { return s3_api_error(req,.forbidden,'AccessDenied','System admin required') }
			return s3_api_error(req,.service_unavailable,'ServiceUnavailable','Storage status unavailable')
		}
		mut response := http.new_response(status:.ok,body:body)
		response.header.set(.content_type,'application/json')
		response.header.set(.cache_control,'no-store')
		return response
	}
	operation := s3_api_multipart_operation(req.method, query)
	state.authorize(user, entry.id, if req.method in [.put, .post, .delete] {
		.writer
	} else {
		.reader
	}) or {
		return s3_api_error(req, .forbidden, 'AccessDenied', 'Access denied')
	}
	if key == '' && req.method == .get && query.len == 1 && 'location' in query && query['location'] == '' {
		return api.bucket_location()
	}
	mounted := api.bucket_mount(name, entry) or {
		return s3_api_error(req, .service_unavailable, 'ServiceUnavailable', 'Bucket backend unavailable')
	}
	if key == '' && req.method == .get && query['uploads'] == '' && 'uploads' in query {
		remote := if mounted.entry.id != '' {
			?storage.S3MountedRepository(mounted.repository)
		} else {
			none
		}
		return s3_api_list_uploads(req, query, name, user.name, entry.location, remote)
	}
	if key == '' && req.method == .post && query.len == 1 && 'delete' in query && query['delete'] == '' {
		remote := if mounted.entry.id != '' {
			?storage.S3MountedRepository(mounted.repository)
		} else {
			none
		}
		return s3_api_delete_objects(req, entry, state, user.name, remote)
	}

	if operation != .none && key != '' {
		remote := if mounted.entry.id != '' {
			?storage.S3MountedRepository(mounted.repository)
		} else {
			none
		}
		// Keep branch credentials and user filenames out of proxy request URLs.
		location := if operation == .upload && key == '_parts' {
			mut repo := storage.S3MultipartRepository.new(entry.location, remote)
			target := repo.part_target(query['uploadId'], user.name) or {
				return s3_api_multipart_error(req, err)
			}
			S3ApiLocation{ branch: target.branch, key: target.key }
		} else {
			s3_api_object_location(key) or {
				return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid multipart object path')
			}
		}
		if location.commit != '' {
			return s3_api_error(req, .method_not_allowed, 'MethodNotAllowed', 'Commit snapshots are immutable')
		}
		if operation in [.create, .upload, .complete] {
			authorize_branch_head(state, user.name, entry.id, location.branch, .direct) or {
				return s3_api_error(req, .forbidden, 'AccessDenied', 'Branch is protected')
			}
		}
		return s3_api_multipart(req, operation, query, name, location, user.name, entry.location, remote, payload, api.config.multipart_ttl_seconds)
	}
	if key == '' && req.method == .head && query.len == 0 {
		mut response := http.new_response(status: .ok)
		response.header.add_custom('x-amz-bucket-region', api.config.region) or {}
		return response
	}
	if key == '_download' && req.method in [.get, .head] && query.len == 2
		&& 'commit' in query && ('file' in query || 'blob' in query) && mounted.entry.id == '' {
		return studio_download(req, entry.location, query, mut transfer)
	}
	list := key == '' && req.method == .get && query['list-type'] == '2'
	if !list && (key == '' || query.len > 0 || req.method !in [.put, .delete, .get, .head]) {
		return s3_api_error(req, .not_implemented, 'NotImplemented', 'Unsupported S3 operation')
	}
	mut remote := ?storage.S3MountedRepository(none)
	mut root := entry.location
	mut base := storage.S3RepositorySnapshot{}
	if mounted.entry.id != '' {
		mut repository := mounted.repository
		base, root = repository.refresh(none) or { return s3_api_repository_error(req, err) }
		remote = repository
	}
	default_branch := detect_default_branch(root)
	if list {
		mut db := storage.PersistentDatabase.open_published(root, default_branch) or {
			return s3_api_repository_error(req, err)
		}
		defer { db.close_without_checkpoint() }
		return api.list_objects(req, query, entry.id, mut db, default_branch)
	}
	location := s3_api_object_location(key) or {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Expected branches/<branch>/<key> or commits/<cid>/<key>')
	}
	if req.method in [.put, .delete] {
		if location.commit != '' {
			return s3_api_error(req, .method_not_allowed, 'MethodNotAllowed', 'Commit snapshots are immutable')
		}
		authorize_branch_head(state, user.name, entry.id, location.branch, .direct) or {
			return s3_api_error(req, .forbidden, 'AccessDenied', 'Branch is protected')
		}
		if req.method == .delete {
			return s3_api_delete_object(req, root, default_branch, location, user.name, remote, base)
		}
		return s3_api_put_object(req, root, default_branch, location, user.name, remote, base)
	}
	mut db := storage.PersistentDatabase.open_published(root, default_branch) or {
		return s3_api_repository_error(req, err)
	}
	defer { db.close_without_checkpoint() }
	return s3_api_get_object(req, root, mut db, location, mut transfer)
}

fn (api S3ApiHandler) exposes(name string, entry pollymeta.Database) bool {
	return !entry.is_system && entry.engine == 'pollytree' && api.allows_bucket(name)
		&& (!entry.is_s3() || name in api.mounts || (api.discover && entry.is_s3_managed_bucket()))
}

fn (api S3ApiHandler) list_buckets(entries map[string]pollymeta.Database, state pollyhub.SecurityState, user pollyhub.User) http.Response {
	mut buckets := []string{}
	for name in entries.keys().sorted() {
		entry := entries[name]
		if !api.exposes(name, entry) {
			continue
		}
		state.authorize(user, entry.id, .reader) or { continue }
		created := time.unix_nano(entry.created_at).format_rfc3339()
		buckets << '<Bucket><Name>${s3_api_escape(name)}</Name><CreationDate>${created}</CreationDate></Bucket>'
	}
	return s3_api_xml(.ok, '<ListAllMyBucketsResult xmlns="${s3_api_xml_ns}"><Owner><ID>${s3_api_escape(user.name)}</ID></Owner><Buckets>${buckets.join('')}</Buckets></ListAllMyBucketsResult>')
}

fn s3_api_object_location(raw string) !S3ApiLocation {
	parts := raw.split_nth('/', 3)
	if parts.len != 3 {
		return error('invalid object path')
	}
	kind := parts[0]
	ref := urllib.path_unescape(parts[1])!
	key := urllib.path_unescape(parts[2])!
	if ref == '' || key == '' || key.len > 1024 || !utf8.validate_str(key)
		|| key.bytes().any(it < 32 || it == 127) {
		return error('invalid object key')
	}
	return s3_api_location(kind, ref, key)
}

fn s3_api_location(kind string, ref string, key string) !S3ApiLocation {
	return match kind {
		'branches' {
			branch := urllib.path_unescape(ref)!
			if !storage.valid_branch_name(branch) {
				return error('invalid branch')
			}
			S3ApiLocation{ branch: branch, key: key }
		}
		'commits' { S3ApiLocation{ commit: ref, key: key } }
		else { return error('invalid object namespace') }
	}
}

fn s3_api_escape(value string) string {
	return value.replace_each(['&', '&amp;', '<', '&lt;', '>', '&gt;', '"', '&quot;', "'", '&apos;'])
}

fn s3_api_xml(status http.Status, body string) http.Response {
	mut response := http.new_response(
		status: status
		body:   '<?xml version="1.0" encoding="UTF-8"?>' + body
	)
	response.header.set(.content_type, 'application/xml')
	return response
}

fn s3_api_error(req http.Request, status http.Status, code string, message string) http.Response {
	if req.method == .head {
		return http.new_response(status: status)
	}
	return s3_api_xml(status, '<Error><Code>${code}</Code><Message>${message}</Message></Error>')
}

fn s3_api_repository_error(req http.Request, err IError) http.Response {
	return match err.code() {
		404 { s3_api_error(req, .not_found, 'NoSuchKey', 'Key or snapshot does not exist') }
		412 {
			s3_api_error(req, .precondition_failed, 'PreconditionFailed', 'Object precondition failed')
		}
		413 {
			s3_api_error(req, .request_entity_too_large, 'EntityTooLarge', 'Object exceeds upload limit')
		}
		40001 {
			s3_api_error(req, .conflict, 'ConditionalRequestConflict', 'Repository changed. Retry the request.')
		}
		else {
			eprintln('pollyd S3 API: ${err}')
			s3_api_error(req, .internal_server_error, 'InternalError', 'Repository operation failed')
		}
	}
}

fn s3_api_delete_object(req http.Request, root string, default_branch string, location S3ApiLocation, actor string, remote ?storage.S3MountedRepository, base storage.S3RepositorySnapshot) http.Response {
	if req.data.len > 0 || req.header.contains_custom('If-None-Match')
		|| req.header.contains_custom('X-Amz-If-Match-Last-Modified-Time')
		|| req.header.contains_custom('X-Amz-If-Match-Size') {
		return s3_api_error(req, .bad_request, 'InvalidRequest', 'DeleteObject accepts only the If-Match condition and an empty body')
	}
	if_match := s3_api_header(req, 'If-Match')
	cid := if mut repository := remote {
		checkout := repository.checkout(root) or { return s3_api_repository_error(req, err) }
		defer { os.rmdir_all(checkout) or {} }
		result := s3_api_delete_local(checkout, default_branch, location, actor, if_match) or {
			return s3_api_repository_error(req, err)
		}
		if result != '' {
			repository.publish_checkout(checkout, base, map[string][]u8{}) or {
				return s3_api_repository_error(req, err)
			}
		}
		result
	} else {
		s3_api_delete_local(root, default_branch, location, actor, if_match) or {
			return s3_api_repository_error(req, err)
		}
	}
	mut response := http.new_response(status: .no_content)
	if cid != '' {
		response.header.add_custom('x-polly-commit', cid) or {}
	}
	return response
}

fn s3_api_delete_local(root string, default_branch string, location S3ApiLocation, actor string, if_match string) !string {
	mut db := storage.PersistentDatabase.open_with_journal(root, default_branch)!
	defer { db.close_without_checkpoint() }
	return db.s3_endpoint_delete(location.branch, location.key, actor, if_match)
}

fn s3_api_put_object(req http.Request, root string, default_branch string, location S3ApiLocation, actor string, remote ?storage.S3MountedRepository, base storage.S3RepositorySnapshot) http.Response {
	none_match := s3_api_header(req, 'If-None-Match')
	if_match := s3_api_header(req, 'If-Match')
	if (none_match != '' && none_match != '*') || (none_match != '' && if_match != '') {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid PutObject preconditions')
	}
	for key in req.header.keys() {
		name := key.to_lower()
		if name.starts_with('x-amz-') && !name.starts_with('x-amz-checksum-') && name !in [
			'x-amz-content-sha256',
			'x-amz-date',
			'x-amz-sdk-checksum-algorithm',
			'x-amz-user-agent',
		] {
			return s3_api_error(req, .not_implemented, 'NotImplemented', 'Unsupported PutObject option')
		}
	}
	input := storage.S3EndpointPut{
		key:          location.key
		content_type: s3_api_header(req, 'Content-Type')
		actor:        actor
		if_match:     if_match
		create_only:  none_match == '*'
		data:         req.data.bytes()
	}
	checksums := s3_api_validate_put_checksums(req, input.data) or {
		return s3_api_error(req, .bad_request, 'BadDigest', 'Invalid or unsupported object checksum')
	}

	object := if mut repository := remote {
		checkout := repository.checkout(root) or { return s3_api_repository_error(req, err) }
		defer { os.rmdir_all(checkout) or {} }
		result := s3_api_put_local(checkout, default_branch, location.branch, input) or {
			return s3_api_repository_error(req, err)
		}
		repository.publish_checkout(checkout, base, map[string][]u8{}) or {
			return s3_api_repository_error(req, err)
		}
		result
	} else {
		s3_api_put_local(root, default_branch, location.branch, input) or {
			return s3_api_repository_error(req, err)
		}
	}
	mut response := http.new_response(status: .ok)
	response.header.set(.etag, object.etag)
	response.header.add_custom('x-polly-commit', object.commit_cid) or {}
	for name, value in checksums {
		response.header.add_custom(name, value) or {}
	}
	return response
}

fn s3_api_put_local(root string, default_branch string, branch string, input storage.S3EndpointPut) !storage.S3EndpointPutResult {
	mut db := storage.PersistentDatabase.open_with_journal(root, default_branch)!
	defer { db.close_without_checkpoint() }
	return db.s3_endpoint_put(branch, input)
}

fn s3_api_etag_match(header string, etag string) bool {
	return header.split(',').any(it.trim_space() == '*' || it.trim_space() == etag)
}

fn s3_api_get_object(req http.Request, root string, mut db storage.PersistentDatabase, location S3ApiLocation, mut transfer S3ApiTransfer) http.Response {
	cid := db.s3_endpoint_snapshot(location.branch, location.commit) or { return s3_api_repository_error(req, err) }
	object := db.s3_endpoint_object(cid, location.key) or { return s3_api_repository_error(req, err) }
	return s3_api_serve_object(req, root, cid, object, true, mut transfer)
}

fn studio_download(req http.Request, root string, query map[string]string, mut transfer S3ApiTransfer) http.Response {
	mut db := storage.PersistentDatabase.open_published(root, detect_default_branch(root)) or {
		return s3_api_repository_error(req, err)
	}
	defer { db.close_without_checkpoint() }
	cid := db.s3_endpoint_snapshot('', query['commit']) or { return s3_api_repository_error(req, err) }
	object := if 'blob' in query {
		ref := db.blob_store().download_ref(query['blob'], cid) or {
			return s3_api_error(req, .forbidden, 'AccessDenied', 'Invalid or expired BLOB download')
		}
		storage.S3EndpointObject{digest: ref.digest, size: ref.size, etag: '"' + ref.digest + '"'}
	} else {
		key := hex.decode(query['file']) or {
			return s3_api_error(req,.bad_request,'InvalidArgument','Invalid file key')
		}
		db.s3_endpoint_object(cid, key.bytestr()) or { return s3_api_repository_error(req, err) }
	}
	mut response := s3_api_serve_object(req, root, cid, object, false, mut transfer)
	// Untrusted uploads must never become executable same-origin documents.
	response.header.set(.content_type, 'application/octet-stream')
	response.header.set(.content_disposition, 'attachment')
	response.header.set(.cache_control, 'private, no-store')
	response.header.add_custom('X-Content-Type-Options', 'nosniff') or {}
	response.header.add_custom('Content-Security-Policy', "default-src 'none'; sandbox") or {}
	return response
}

fn s3_api_serve_object(req http.Request, root string, cid string, object storage.S3EndpointObject, ranged_head bool, mut transfer S3ApiTransfer) http.Response {
	if_match := s3_api_header(req, 'If-Match')
	if if_match != '' && !s3_api_etag_match(if_match, object.etag) {
		return s3_api_repository_error(req, error_with_code('object precondition failed', 412))
	}
	if s3_api_etag_match(s3_api_header(req, 'If-None-Match'), object.etag) {
		mut response := http.new_response(status: .not_modified)
		response.header.set(.etag, object.etag)
		return response
	}
	validator := s3_api_header(req, 'If-Range')
	// S3 HeadObject reports the selected length. Studio's metadata
	// probe always needs the full size before it resumes a download.
	range := if (req.method == .get || (ranged_head && req.method == .head)) && (validator == '' || validator == object.etag
		|| (object.modified > 0 && validator == time.unix(object.modified).http_header_string())) {
		s3_api_header(req, 'Range')
	} else { '' }
	start, end := if range == '' {
		i64(0), object.size
	} else {
		s3_api_range(range, object.size) or {
			mut response := s3_api_error(req, .requested_range_not_satisfiable, 'InvalidRange', 'Requested range is not satisfiable')
			response.header.set(.content_range, 'bytes */${object.size}')
			return response
		}
	}
	if req.method == .get {
		plan := storage.plan_s3_endpoint_range(root, object, start, end) or {
			return s3_api_repository_error(req, err)
		}
		transfer.download = plan
	}
	mut response := http.new_response(
		status: if range != '' && req.method == .get { .partial_content } else { .ok }
	)
	response.header.set(.content_length, (end - start).str())
	response.header.set(.content_type, if object.content_type == '' {
		'application/octet-stream'
	} else {
		object.content_type
	})
	response.header.set(.etag, object.etag)
	if object.modified > 0 {
		response.header.set(.last_modified, time.unix(object.modified).http_header_string())
	}
	response.header.set(.accept_ranges, 'bytes')
	response.header.add_custom('x-polly-commit', cid) or {}
	if range != '' && req.method == .get {
		response.header.set(.content_range, 'bytes ${start}-${end - 1}/${object.size}')
	}
	return response
}

fn s3_api_range(header string, size i64) !(i64, i64) {
	if !header.starts_with('bytes=') || size == 0 {
		return error('invalid range')
	}
	bounds := header['bytes='.len..].split('-')
	if bounds.len != 2 {
		return error('invalid range')
	}
	if bounds[0] == '' {
		count := s3_api_unsigned(bounds[1])!
		if count == 0 {
			return error('invalid suffix range')
		}
		return if count >= u64(size) { i64(0) } else { size - i64(count) }, size
	}
	first := s3_api_unsigned(bounds[0])!
	if first >= u64(size) {
		return error('range starts beyond object')
	}
	if bounds[1] == '' {
		return i64(first), size
	}
	last := s3_api_unsigned(bounds[1])!
	if last < first {
		return error('invalid range')
	}
	return i64(first), if last >= u64(size - 1) { size } else { i64(last) + 1 }
}

fn s3_api_unsigned(value string) !u64 {
	if value == '' || !value.bytes().all(it >= `0` && it <= `9`) {
		return error('expected unsigned integer')
	}
	return strconv.parse_uint(value, 10, 64)
}

fn managed_entries(registry pollymeta.Registry, dir string, explicit map[string]pollymeta.Database) !map[string]pollymeta.Database {
	mut result := map[string]pollymeta.Database{}
	for name, entry in registry.connectable_databases()! {
		if name in explicit || name != entry.name || entry.engine != 'pollytree' || entry.is_system || entry.is_s3() { continue }
		if dir != '' && registry.is_managed_database(entry) { result[name] = entry }
	}
	return result
}

fn (api S3ApiHandler) bucket_entries() !map[string]pollymeta.Database {
	if api.discover { return api.registry.connectable_databases()! }
	if api.managed_dir == '' { return api.entries }
	mut entries := api.entries.clone()
	for name, entry in managed_entries(api.registry, api.managed_dir, api.entries)! {
		if api.allows_bucket(name) { entries[name] = entry }
	}
	return entries
}
