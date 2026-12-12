module main

import encoding.xml
import net.http
import pollyhub
import pollymeta
import storage

fn s3_api_valid_bucket_name(name string) bool {
	return name.len >= 3 && name.len <= 63 && name[0] != `-` && name[name.len - 1] != `-`
		&& name.bytes().all((it >= `a` && it <= `z`) || it.is_digit() || it == `-`)
		&& !name.starts_with('xn--') && !name.starts_with('sthree-')
		&& !name.starts_with('amzn-s3-demo-') && !name.ends_with('-s3alias')
		&& !name.ends_with('--ol-s3') && !name.ends_with('--x-s3') && !name.ends_with('--table-s3')
}

fn (api S3ApiHandler) allows_bucket(name string) bool {
	return name in api.config.databases || api.config.databases == ['*']
}

fn (api S3ApiHandler) bucket_mount(name string, entry pollymeta.Database) !S3Mount {
	if mount := api.mounts[name] {
		return mount
	}
	if api.discover && entry.is_s3_managed_bucket() {
		return api.backend_config.managed_bucket_mount(entry)
	}
	return S3Mount{}
}

fn (api S3ApiHandler) create_bucket(req http.Request, name string, user pollyhub.User) http.Response {
	if !api.discover {
		return s3_api_error(req, .not_implemented, 'NotImplemented', 'Bucket creation requires Meta discovery')
	}
	if !user.sysadmin || !api.allows_bucket(name) {
		return s3_api_error(req, .forbidden, 'AccessDenied', 'Bucket creation requires a system administrator and an exposed name')
	}
	if !s3_api_valid_bucket_name(name) {
		return s3_api_error(req, .bad_request, 'InvalidBucketName', 'Invalid bucket name')
	}
	if req.data != '' {
		region := s3_api_bucket_region(req.data) or {
			return s3_api_error(req, .bad_request, 'MalformedXML', 'Invalid CreateBucketConfiguration XML')
		}
		if region != api.config.region {
			return s3_api_error(req, .bad_request, 'IllegalLocationConstraintException', 'LocationConstraint differs from the endpoint region')
		}
	}
	for key in req.header.keys() {
		header := key.to_lower()
		if header.starts_with('x-amz-') && header !in ['x-amz-content-sha256', 'x-amz-date',
			'x-amz-user-agent'] {
			return s3_api_error(req, .not_implemented, 'NotImplemented', 'Unsupported CreateBucket option')
		}
	}
	backend := api.backend_config
	initialize := fn [backend, name] (path string) !string {
		mut db := storage.PersistentDatabase.init(path, 'main')!
		db.close()!
		if !backend.selects(name) {
			return ''
		}
		mut store := backend.object_store()!
		base := backend.bucket_backend_root()!
		id := storage.initialize_s3_managed_bucket(mut store, path)!
		return '${base}/repos/${id}'
	}
	api.registry.create_managed_bucket(name, user.id, initialize) or {
		if err.code() == pollymeta.duplicate_database_name {
			entries := api.registry.connectable_databases() or { map[string]pollymeta.Database{} }
			entry := entries[name] or { pollymeta.Database{} }
			if entry.owner_user_id == user.id && api.registry.is_managed_bucket(entry) {
				return s3_api_error(req, .conflict, 'BucketAlreadyOwnedByYou', 'Bucket already exists')
			}
			return s3_api_error(req, .conflict, 'BucketAlreadyExists', 'Bucket name is already in use')
		}
		eprintln('pollyd S3 CreateBucket: ${err}')
		return s3_api_error(req, .internal_server_error, 'InternalError', 'Could not create bucket')
	}
	mut response := http.new_response(status: .ok)
	response.header.set(.location, '/${name}')
	response.header.add_custom('x-amz-bucket-region', api.config.region) or {}
	return response
}

fn s3_api_bucket_region(body string) !string {
	if body.len > 8192 || body.contains('<!') {
		return error('invalid bucket configuration')
	}
	config := xml.XMLDocument.from_string(body)!
	if config.root.name != 'CreateBucketConfiguration' {
		return error('invalid bucket configuration')
	}
	for child in config.root.children {
		if child is string && child.trim_space() == '' {
			continue
		}
		if child !is xml.XMLNode || child.name != 'LocationConstraint' {
			return error('invalid bucket configuration')
		}
	}
	return s3_api_xml_field(config.root, 'LocationConstraint')
}

fn (api S3ApiHandler) delete_bucket(req http.Request, name string, entry pollymeta.Database, state pollyhub.SecurityState, user pollyhub.User) http.Response {
	if !api.discover || !api.registry.is_managed_bucket(entry) {
		return s3_api_error(req, .not_implemented, 'NotImplemented', 'DeleteBucket requires a bucket created by the S3 API')
	}
	state.authorize(user, entry.id, .admin) or {
		return s3_api_error(req, .forbidden, 'AccessDenied', 'Bucket deletion requires database admin permission')
	}
	if req.data != '' {
		return s3_api_error(req, .bad_request, 'InvalidRequest', 'DeleteBucket requires an empty request body')
	}
	empty := api.bucket_empty(name, entry) or {
		eprintln('pollyd S3 DeleteBucket: ${err}')
		return s3_api_error(req, .internal_server_error, 'InternalError', 'Could not check bucket contents')
	}
	if !empty {
		return s3_api_error(req, .conflict, 'BucketNotEmpty', 'Bucket has live objects, SQL tables or active multipart uploads')
	}
	api.registry.archive_managed_bucket(entry) or {
		if err.code() == 404 {
			return s3_api_error(req, .not_found, 'NoSuchBucket', 'Bucket does not exist')
		}
		return s3_api_error(req, .internal_server_error, 'InternalError', 'Could not delete bucket')
	}
	return http.new_response(status: .no_content)
}

fn (api S3ApiHandler) bucket_empty(name string, entry pollymeta.Database) !bool {
	mut root := entry.location
	mut remote := ?storage.S3MountedRepository(none)
	mounted := api.bucket_mount(name, entry)!
	if mounted.entry.id != '' {
		mount := mounted
		mut repository := mount.repository
		_, root = repository.refresh(none)!
		remote = repository
	}
	mut uploads := storage.S3MultipartRepository.new(root, remote)
	if uploads.active_uploads('')!.len > 0 {
		return false
	}
	mut db := storage.PersistentDatabase.open_published(root, entry.default_branch)!
	defer { db.close_without_checkpoint() }
	if db.table_names().any(it != storage.s3_endpoint_table_name) {
		return false
	}
	for branch in db.branch_names() {
		cid := db.s3_endpoint_snapshot(branch, '')!
		if db.s3_endpoint_scan(cid, '', 1)!.len != 0 {
			return false
		}
	}
	return true
}

fn (api S3ApiHandler) bucket_location() http.Response {
	region := if api.config.region == 'us-east-1' { '' } else { s3_api_escape(api.config.region) }
	return s3_api_xml(.ok, '<LocationConstraint xmlns="${s3_api_xml_ns}">${region}</LocationConstraint>')
}
