module main

import encoding.utf8
import encoding.xml
import net.http
import os
import pollyhub
import pollymeta
import storage

struct S3BatchDeleteObject {
	key         string
	etag        string
	unsupported bool
}

fn s3_api_batch_delete_xml(body string) !([]S3BatchDeleteObject, bool) {
	if body.len > 2 * 1024 * 1024 || body.contains('<!') {
		return error('invalid delete document')
	}
	doc := xml.XMLDocument.from_string(body)!
	if doc.root.name != 'Delete' {
		return error('expected Delete element')
	}
	mut requested := []S3BatchDeleteObject{}
	mut quiet := false
	mut seen_quiet := false
	for child in doc.root.children {
		if child is string && child.trim_space() == '' {
			continue
		}
		if child !is xml.XMLNode {
			return error('invalid Delete element')
		}
		match child.name {
			'Object' {
				mut fields := map[string]string{}
				for field in child.children {
					if field is string && field.trim_space() == '' {
						continue
					}
					if field !is xml.XMLNode || field.name in fields || field.children.len != 1 {
						return error('invalid deleted object field')
					}
					value := field.children[0]
					if value !is string {
						return error('invalid deleted object field')
					}
					fields[field.name] = value
				}
				if fields['Key'] == '' {
					return error('missing object key')
				}
				requested << S3BatchDeleteObject{
					key:         fields['Key']
					etag:        fields['ETag'].trim_space()
					unsupported: fields.keys().any(it !in ['Key', 'ETag'])
				}
			}
			'Quiet' {
				if seen_quiet || child.children.len != 1 {
					return error('invalid Quiet value')
				}
				value := child.children[0]
				if value !is string {
					return error('invalid Quiet value')
				}
				quiet = match value.trim_space() {
					'true', '1' { true }
					'false', '0' { false }
					else { return error('invalid Quiet value') }
				}
				seen_quiet = true
			}
			else { return error('invalid Delete element') }
		}
	}
	if requested.len == 0 || requested.len > 1000 {
		return error('invalid delete batch size')
	}
	return requested, quiet
}

fn s3_api_delete_objects(req http.Request, entry pollymeta.Database, state pollyhub.SecurityState, actor string, remote ?storage.S3MountedRepository) http.Response {
	if req.header.contains_custom('If-Match') || req.header.contains_custom('If-None-Match') {
		return s3_api_error(req, .bad_request, 'InvalidRequest', 'Use an ETag in each Object element for conditional deletion')
	}
	checksums := s3_api_validate_put_checksums(req, req.data.bytes()) or {
		return s3_api_error(req, .bad_request, 'BadDigest', 'Invalid delete request checksum')
	}
	if !req.header.contains_custom('Content-MD5') && checksums.len == 0 {
		return s3_api_error(req, .bad_request, 'InvalidRequest', 'DeleteObjects requires a checksum')
	}
	requested, quiet := s3_api_batch_delete_xml(req.data) or {
		return s3_api_error(req, .bad_request, 'MalformedXML', 'Invalid delete request XML')
	}
	mut groups := map[string][]storage.S3EndpointDelete{}
	mut indexes := map[string][]int{}
	mut statuses := []int{len: requested.len}
	for i, object in requested {
		parts := object.key.split_nth('/', 3)
		if object.unsupported || (parts.len > 0 && parts[0] == 'commits') {
			statuses[i] = 501
			continue
		}
		if parts.len != 3 || parts[2] == '' || parts[2].len > 1024 || !utf8.validate_str(parts[2])
			|| parts[2].bytes().any(it < 32 || it == 127) {
			statuses[i] = 400
			continue
		}
		location := s3_api_location(parts[0], parts[1], parts[2]) or {
			statuses[i] = 400
			continue
		}
		authorize_branch_head(state, actor, entry.id, location.branch, .direct) or {
			statuses[i] = 403
			continue
		}
		groups[location.branch] << storage.S3EndpointDelete{ key: location.key, if_match: object.etag }
		indexes[location.branch] << i
	}
	for branch in groups.keys().sorted() {
		results := s3_api_delete_branch_batch(entry.location, branch, actor, groups[branch], remote) or {
			code := if err.code() == 40001 {
				409
			} else if err.code() == 404 {
				404
			} else {
				500
			}
			for i in indexes[branch] {
				statuses[i] = code
			}
			continue
		}
		for j, i in indexes[branch] {
			statuses[i] = results[j]
		}
	}
	mut entries := []string{}
	for i, object in requested {
		key := s3_api_escape(object.key)
		if statuses[i] == 0 {
			if !quiet {
				entries << '<Deleted><Key>${key}</Key></Deleted>'
			}
		} else {
			code, message := match statuses[i] {
				400 { 'InvalidArgument', 'Invalid object key' }
				403 { 'AccessDenied', 'Branch is protected' }
				404 { 'NoSuchKey', 'Key or branch does not exist' }
				409 { 'ConditionalRequestConflict', 'Repository changed. Retry the request.' }
				412 { 'PreconditionFailed', 'Object precondition failed' }
				501 { 'NotImplemented', 'Unsupported delete option' }
				else { 'InternalError', 'Repository operation failed' }
			}
			entries << '<Error><Key>${key}</Key><Code>${code}</Code><Message>${message}</Message></Error>'
		}
	}
	return s3_api_xml(.ok, '<DeleteResult xmlns="${s3_api_xml_ns}">${entries.join('')}</DeleteResult>')
}

fn s3_api_delete_branch_batch(root string, branch string, actor string, objects []storage.S3EndpointDelete, remote ?storage.S3MountedRepository) ![]int {
	if mut repository := remote {
		base, restored := repository.refresh(none)!
		checkout := repository.checkout(restored)!
		defer { os.rmdir_all(checkout) or {} }
		cid, statuses := s3_api_delete_batch_local(checkout, base.manifest.default_branch, branch,
			actor, objects)!
		if cid != '' {
			repository.publish_checkout(checkout, base, map[string][]u8{})!
		}
		return statuses
	}
	_, statuses := s3_api_delete_batch_local(root, detect_default_branch(root), branch, actor, objects)!
	return statuses
}

fn s3_api_delete_batch_local(root string, default_branch string, branch string, actor string, objects []storage.S3EndpointDelete) !(string, []int) {
	mut db := storage.PersistentDatabase.open_with_journal(root, default_branch)!
	defer { db.close_without_checkpoint() }
	return db.s3_endpoint_delete_batch(branch, objects, actor)
}
