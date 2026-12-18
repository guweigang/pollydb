module main

import encoding.xml
import net.http
import net.urllib
import storage
import time

enum S3MultipartOperation {
	none
	create
	upload
	list
	complete
	abort
}

fn s3_api_multipart_operation(method http.Method, query map[string]string) S3MultipartOperation {
	if method == .post && query.len == 1 && 'uploads' in query && query['uploads'] == '' {
		return .create
	}
	if query['uploadId'] == '' {
		return .none
	}
	return match method {
		.put {
			if query.len == 2 && 'partNumber' in query { .upload } else { .none }
		}
		.get {
			if query.keys().all(it in ['uploadId', 'part-number-marker', 'max-parts']) {
				.list
			} else {
				.none
			}
		}
		.post {
			if query.len == 1 || (query.len == 2 && query['polly-blob'] in ['stage','verify']) { .complete } else { .none }
		}
		.delete {
			if query.len == 1 { .abort } else { .none }
		}
		else { .none }
	}
}

fn s3_api_multipart_error(req http.Request, err IError) http.Response {
	return match err.code() {
		400 {
			code := if err.msg() in ['InvalidPartOrder', 'InvalidPart', 'EntityTooSmall'] {
				err.msg()
			} else {
				'InvalidArgument'
			}
			s3_api_error(req, .bad_request, code, 'Invalid multipart request')
		}
		404 { s3_api_error(req, .not_found, 'NoSuchUpload', 'Multipart upload does not exist') }
		409 {
			s3_api_error(req, .conflict, 'ConditionalRequestConflict', 'Upload is frozen or conflicted')
		}
		413 {
			s3_api_error(req, .request_entity_too_large, 'EntityTooLarge', 'Multipart size exceeds the configured limit')
		}
		else { s3_api_repository_error(req, err) }
	}
}

fn s3_api_multipart(req http.Request, operation S3MultipartOperation, query map[string]string, name string, location S3ApiLocation, principal string, root string, remote ?storage.S3MountedRepository, payload S3ApiPayload, ttl i64) http.Response {
	target := storage.S3MultipartTarget{ branch: location.branch, key: location.key, actor: principal }
	key := urllib.path_unescape(req.url.all_before('?').all_after('/' + name + '/')) or {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid object key')
	}
	escaped_key := s3_api_escape(key)
	escaped_bucket := s3_api_escape(name)
	id := query['uploadId']
	mut repository := storage.S3MultipartRepository.new(root, remote)
	match operation {
		.create {
			mut current_root := root
			if mut mounted := remote {
				_, current_root = mounted.refresh(none) or { return s3_api_multipart_error(req, err) }
			}
			mut db := storage.PersistentDatabase.open_published(current_root, detect_default_branch(current_root)) or {
				return s3_api_multipart_error(req, err)
			}
			defer { db.close_without_checkpoint() }
			db.s3_endpoint_snapshot(location.branch, '') or {
				return s3_api_error(req, .not_found, 'NoSuchKey', 'Branch does not exist')
			}
			upload_id := repository.create(target, s3_api_header(req, 'Content-Type'), ttl) or {
				return s3_api_multipart_error(req, err)
			}
			return s3_api_xml(.ok, '<InitiateMultipartUploadResult xmlns="${s3_api_xml_ns}"><Bucket>${escaped_bucket}</Bucket><Key>${escaped_key}</Key><UploadId>${upload_id}</UploadId></InitiateMultipartUploadResult>')
		}
		.upload {
			number := s3_api_unsigned(query['partNumber']) or {
				return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid part number')
			}
			if number < 1 || number > 10000 {
				return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid part number')
			}
			checksums := s3_api_spool_checksums(req, payload) or {
				return s3_api_error(req, .bad_request, 'BadDigest', 'Invalid or unsupported part checksum')
			}
			etag := repository.upload_file(id, target, int(number), payload.path, payload.size, payload.md5) or {
				return s3_api_multipart_error(req, err)
			}
			mut response := http.new_response(status: .ok)
			response.header.set(.etag, etag)
			for checksum, value in checksums {
				response.header.add_custom(checksum, value) or {}
			}
			return response
		}
		.list {
			parts := repository.list(id, target) or { return s3_api_multipart_error(req, err) }
			return s3_api_list_parts(req, query, escaped_bucket, escaped_key, parts)
		}
		.complete {
			completion := s3_api_parse_completion(req) or {
				return s3_api_error(req, .bad_request, 'MalformedXML', 'Invalid multipart completion')
			}
			if 'polly-blob' in query {
				upload := if query['polly-blob'] == 'verify' {
					repository.poll_blob(id, target, completion) or { return s3_api_multipart_error(req, err) }
				} else {
					repository.seal_blob(id, target, completion) or { return s3_api_multipart_error(req, err) }
				}
				if upload.ticket == '' { return s3_api_xml(.accepted, '<Verifying/>') }
				return s3_api_xml(.ok, '<BlobUpload><Ticket>${upload.ticket}</Ticket><Digest>${upload.checksum}</Digest><Size>${upload.size}</Size></BlobUpload>')
			}
			result := repository.complete(id, target, completion) or {
				return s3_api_multipart_error(req, err)
			}
			mut response := s3_api_xml(.ok, '<CompleteMultipartUploadResult xmlns="${s3_api_xml_ns}"><Location>${s3_api_escape(req.url.all_before('?'))}</Location><Bucket>${escaped_bucket}</Bucket><Key>${escaped_key}</Key><ETag>${s3_api_escape(result.etag)}</ETag></CompleteMultipartUploadResult>')
			response.header.set(.etag, result.etag)
			response.header.add_custom('x-polly-commit', result.commit_cid) or {}
			return response
		}
		.abort {
			repository.abort(id, target) or { return s3_api_multipart_error(req, err) }
			return http.new_response(status: .no_content)
		}
		.none {
			return s3_api_error(req, .not_implemented, 'NotImplemented', 'Unsupported multipart operation')
		}
	}
}

fn s3_api_list_parts(req http.Request, query map[string]string, bucket string, key string, parts []storage.S3MultipartPart) http.Response {
	marker := s3_api_unsigned(query['part-number-marker'] or { '0' }) or {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid part number marker')
	}
	limit := s3_api_unsigned(query['max-parts'] or { '1000' }) or {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid max-parts value')
	}
	if marker > 10000 || limit < 1 || limit > 1000 {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid list parts limits')
	}
	mut entries := []string{}
	mut last := int(marker)
	mut truncated := false
	for part in parts {
		if part.number <= int(marker) {
			continue
		}
		if entries.len == int(limit) {
			truncated = true
			break
		}
		last = part.number
		modified := time.unix(part.modified).format_rfc3339()
		entries << '<Part><PartNumber>${part.number}</PartNumber><LastModified>${modified}</LastModified><ETag>${s3_api_escape(part.etag)}</ETag><Size>${part.size}</Size></Part>'
	}
	next := if truncated { '<NextPartNumberMarker>${last}</NextPartNumberMarker>' } else { '' }
	id := s3_api_escape(query['uploadId'])
	return s3_api_xml(.ok, '<ListPartsResult xmlns="${s3_api_xml_ns}"><Bucket>${bucket}</Bucket><Key>${key}</Key><UploadId>${id}</UploadId><PartNumberMarker>${marker}</PartNumberMarker>${next}<MaxParts>${limit}</MaxParts><IsTruncated>${truncated}</IsTruncated>${entries.join('')}</ListPartsResult>')
}

fn s3_api_parse_completion(req http.Request) !storage.S3MultipartComplete {
	if req.data.len > 2 * 1024 * 1024 || req.data.contains('<!') {
		return error('invalid multipart XML')
	}
	if_match := s3_api_header(req, 'If-Match')
	none_match := s3_api_header(req, 'If-None-Match')
	if none_match != '' && (none_match != '*' || if_match != '') {
		return error('invalid multipart conditions')
	}
	document := xml.XMLDocument.from_string(req.data)!
	if document.root.name != 'CompleteMultipartUpload' {
		return error('invalid multipart XML root')
	}
	mut items := []storage.S3MultipartSelection{}
	for child in document.root.children {
		if child is string && child.trim_space() == '' {
			continue
		}
		if child !is xml.XMLNode || child.name != 'Part' {
			return error('expected multipart part')
		}
		part := child as xml.XMLNode
		number := s3_api_unsigned(s3_api_xml_field(part, 'PartNumber')!)!
		etag := s3_api_xml_field(part, 'ETag')!
		if number < 1 || number > 10000 || etag == '' {
			return error('invalid multipart part')
		}
		items << storage.S3MultipartSelection{ number: int(number), etag: etag }
	}
	return storage.S3MultipartComplete{ parts: items, if_match: if_match, create_only: none_match == '*' }
}

fn s3_api_xml_field(part xml.XMLNode, field string) !string {
	children := part.get_elements_by_tag(field)
	if children.len != 1 || children[0].children.len != 1 {
		return error('invalid multipart XML field')
	}
	value := children[0].children[0]
	if value is string {
		return value.trim_space()
	}
	return error('invalid multipart XML text')
}
