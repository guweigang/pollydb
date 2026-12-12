module main

import crypto.hmac
import encoding.base64
import encoding.utf8
import json2
import net.http
import net.s3
import storage
import time

struct S3ListCursor {
	bucket    string
	prefix    string
	delimiter string
	cid       string
	last      string
}

fn (api S3ApiHandler) list_token(cursor S3ListCursor) string {
	body := base64.url_encode_str(json2.encode(cursor))
	return body + '.' + s3.hmac_sha256(api.secret.bytes(), ('s3-list:' + body).bytes()).hex()
}

fn (api S3ApiHandler) read_list_token(token string) !S3ListCursor {
	parts := token.split('.')
	if parts.len != 2 || token.len > 8192 {
		return error('invalid continuation token')
	}
	expected := s3.hmac_sha256(api.secret.bytes(), ('s3-list:' + parts[0]).bytes()).hex()
	if !hmac.equal(expected.bytes(), parts[1].bytes()) {
		return error('invalid continuation token')
	}
	return json2.decode[S3ListCursor](base64.url_decode_str(parts[0]))
}

fn s3_api_list_location(prefix string, default_branch string) !S3ApiLocation {
	stem := 'branches/${s3.uri_encode(default_branch, true)}/'
	parts := prefix.split_nth('/', 3)
	if parts.len == 3 && parts[0] in ['branches', 'commits'] && parts[1] != '' {
		ref := s3_api_location(parts[0], parts[1], parts[2])!
		return S3ApiLocation{ ...ref, key: parts[2], stem: '${parts[0]}/${parts[1]}/' }
	}
	return S3ApiLocation{ branch: default_branch, stem: stem }
}

fn s3_api_list_field(value string, encode bool) string {
	return s3_api_escape(if encode { s3.uri_encode_query(value) } else { value })
}

fn (api S3ApiHandler) list_objects(req http.Request, query map[string]string, bucket_id string, mut db storage.PersistentDatabase, default_branch string) http.Response {
	for key, value in query {
		if key !in ['list-type', 'prefix', 'delimiter', 'max-keys', 'encoding-type',
			'continuation-token', 'start-after'] || !utf8.validate_str(value) || value.bytes().any(it < 32 || it == 127) {
			return s3_api_error(req, .bad_request, 'InvalidArgument', 'Unsupported ListObjectsV2 argument')
		}
	}
	prefix := query['prefix']
	delimiter := query['delimiter']
	encoding := query['encoding-type']
	if (encoding != '' && encoding != 'url') || prefix.len > 2048 || delimiter.len > 1024
		|| query['start-after'].len > 2048 {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid ListObjectsV2 argument')
	}
	limit_value := query['max-keys']
	limit := if limit_value == '' {
		1000
	} else {
		value := s3_api_unsigned(limit_value) or {
			return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid max-keys')
		}
		if value > 1000 { 1000 } else { int(value) }
	}
	location := s3_api_list_location(prefix, default_branch) or {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid snapshot prefix')
	}
	token := query['continuation-token']
	mut after := query['start-after']
	mut cid := ''
	if token != '' {
		cursor := api.read_list_token(token) or {
			return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid continuation token')
		}
		if cursor.bucket != bucket_id || cursor.prefix != prefix || cursor.delimiter != delimiter {
			return s3_api_error(req, .bad_request, 'InvalidArgument', 'Continuation token does not match the list')
		}
		cid = db.s3_endpoint_snapshot('', cursor.cid) or { return s3_api_repository_error(req, err) }
		after = cursor.last
	} else {
		cid = db.s3_endpoint_snapshot(location.branch, location.commit) or { return s3_api_repository_error(req, err) }
	}
	mut children := []string{}
	mut last := after
	mut truncated := false
	if limit > 0 && (location.stem.starts_with(prefix) || prefix.starts_with(location.stem)) {
		children, last, truncated = s3_api_list_entries(mut db, cid, location, prefix, delimiter,
			after, limit, encoding == 'url') or { return s3_api_repository_error(req, err) }
	}
	next := if truncated {
		api.list_token(S3ListCursor{bucket_id, prefix, delimiter, cid, last})
	} else {
		''
	}
	encode := encoding == 'url'
	mut body := '<ListBucketResult xmlns="${s3_api_xml_ns}"><Name>${s3_api_escape(req.url[1..].all_before('?').all_before('/'))}</Name>'
	body += '<Prefix>${s3_api_list_field(prefix, encode)}</Prefix><MaxKeys>${limit}</MaxKeys>'
	body += '<KeyCount>${children.len}</KeyCount><IsTruncated>${truncated}</IsTruncated>'
	if delimiter != '' {
		body += '<Delimiter>${s3_api_list_field(delimiter, encode)}</Delimiter>'
	}
	if encode {
		body += '<EncodingType>url</EncodingType>'
	}
	if token != '' {
		body += '<ContinuationToken>${token}</ContinuationToken>'
	}
	if query['start-after'] != '' {
		body += '<StartAfter>${s3_api_list_field(query['start-after'], encode)}</StartAfter>'
	}
	if next != '' {
		body += '<NextContinuationToken>${next}</NextContinuationToken>'
	}
	body += children.join('') + '</ListBucketResult>'
	return s3_api_xml(.ok, body)
}

fn s3_api_list_entries(mut db storage.PersistentDatabase, cid string, location S3ApiLocation, prefix string, delimiter string, after string, limit int, encode bool) !([]string, string, bool) {
	mut children := []string{cap: limit}
	mut last := after
	mut start := location.key
	if after.starts_with(location.stem) && after[location.stem.len..] > start {
		start = after[location.stem.len..]
	}
	for {
		rows := db.s3_endpoint_scan(cid, start, 128)!
		for object in rows {
			if !object.key.starts_with(location.key) {
				return children, last, false
			}
			key := location.stem + object.key
			mut name := key
			if delimiter != '' {
				suffix := key[prefix.len..]
				if index := suffix.index(delimiter) {
					name = key[..prefix.len + index + delimiter.len]
				}
			}
			if name <= last {
				continue
			}
			if children.len == limit {
				return children, last, true
			}
			last = name
			field := s3_api_list_field(name, encode)
			if name != key || (delimiter != '' && key[prefix.len..].contains(delimiter)) {
				children << '<CommonPrefixes><Prefix>${field}</Prefix></CommonPrefixes>'
			} else {
				children << '<Contents><Key>${field}</Key><LastModified>${time.unix(object.modified).format_rfc3339()}</LastModified><ETag>${s3_api_escape(object.etag)}</ETag><Size>${object.size}</Size><StorageClass>STANDARD</StorageClass></Contents>'
			}
		}
		if rows.len < 128 {
			return children, last, false
		}
		start = rows.last().key + '\x00'
	}
	return children, last, false
}
