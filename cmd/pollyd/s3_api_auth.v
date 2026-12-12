module main

import crypto.hmac
import net.http
import net.s3
import net.urllib
import time

fn s3_api_header(req http.Request, key string) string {
	return req.header.get_custom(key) or { '' }
}

fn s3_api_query(raw string) !map[string]string {
	mut query := map[string]string{}
	if raw == '' {
		return query
	}
	for pair in raw.split('&') {
		key := urllib.path_unescape(pair.all_before('='))!
		if key == '' || key in query {
			return error('invalid query parameters')
		}
		query[key] = urllib.path_unescape(if pair.contains('=') { pair.all_after('=') } else { '' })!
	}
	return query
}

const s3_presign_fields = ['X-Amz-Algorithm', 'X-Amz-Credential', 'X-Amz-Date', 'X-Amz-Expires',
	'X-Amz-SignedHeaders', 'X-Amz-Signature']

fn (api S3ApiHandler) authenticate(req http.Request, query map[string]string, payload_sha string) !string {
	auth := s3_api_header(req, 'Authorization')
	presigned := 'X-Amz-Algorithm' in query
	mut fields := map[string]string{}
	mut date := s3_api_header(req, 'X-Amz-Date')
	mut lifetime := 15 * time.minute
	if presigned {
		if auth != '' || query['X-Amz-Algorithm'] != 'AWS4-HMAC-SHA256'
			|| req.method !in [.get, .head, .put] || 'X-Amz-Security-Token' in query {
			return error('invalid presigned request')
		}
		seconds := s3_api_unsigned(query['X-Amz-Expires'])!
		if seconds == 0 || seconds > 604800 {
			return error('invalid presigned expiration')
		}
		lifetime = i64(seconds) * time.second
		date = query['X-Amz-Date']
		for key in ['Credential', 'SignedHeaders', 'Signature'] {
			fields[key] = query['X-Amz-' + key]
		}
	} else {
		if !auth.starts_with('AWS4-HMAC-SHA256 ') {
			return error('AWS Signature Version 4 required')
		}
		for part in auth['AWS4-HMAC-SHA256 '.len..].split(',') {
			field := part.trim_space()
			key := field.all_before('=')
			if key == '' || key in fields {
				return error('invalid signature fields')
			}
			fields[key] = field.all_after('=')
		}
	}
	scope := fields['Credential'].split('/')
	if scope.len != 5 || scope[2] != api.config.region
		|| scope[3] != 's3' || scope[4] != 'aws4_request' || fields.len != 3 {
		return error('invalid credential scope')
	}
	credential := api.credential(scope[0])!
	if date.len != 16 || date[..8] != scope[1] {
		return error('invalid signing date')
	}
	signed_at := time.parse_rfc3339('${date[..4]}-${date[4..6]}-${date[6..8]}T${date[9..11]}:${date[11..13]}:${date[13..15]}Z')!
	delta := time.utc() - signed_at
	if s3.format_amz_date(signed_at) != date || delta > lifetime || delta < -15 * time.minute {
		return error('signing date outside allowed clock skew')
	}
	signed := fields['SignedHeaders'].split(';')
	if signed != signed.sorted() || 'host' !in signed || (!presigned && 'x-amz-date' !in signed) {
		return error('invalid signed headers')
	}
	mut headers := map[string]string{}
	for key in signed {
		values := req.header.custom_values(key)
		if values.len == 0 || key in headers || key != key.to_lower() {
			return error('invalid signed header')
		}
		headers[key] = values.join(',')
	}
	if req.header.custom_values('Host').len != 1 || s3_api_header(req, 'X-Amz-Security-Token') != '' {
		return error('invalid host or unsupported session credential')
	}
	payload := s3_api_header(req, 'X-Amz-Content-Sha256')
	if presigned {
		// A presigned URL only binds extra x-amz headers if they were signed.
		for header in req.header.keys() {
			name := header.to_lower()
			if name.starts_with('x-amz-') && name !in signed && name != 'x-amz-user-agent' {
				return error('unsigned S3 request header')
			}
		}
		if payload != '' && payload != 'UNSIGNED-PAYLOAD' && payload != payload_sha {
			return error('invalid presigned payload checksum')
		}
	} else {
		if payload != 'UNSIGNED-PAYLOAD' && payload != payload_sha {
			return error('invalid payload checksum')
		}
		if payload == 'UNSIGNED-PAYLOAD' && req.method in [.put, .post] {
			return error('a write requires a signed payload')
		}
	}
	mut encoded := map[string]string{}
	for key, value in query {
		if presigned && key == 'X-Amz-Signature' {
			continue
		}
		encoded[s3.uri_encode_query(key)] = s3.uri_encode_query(value)
	}
	mut pairs := []string{cap: encoded.len}
	for key in encoded.keys().sorted() {
		pairs << '${key}=${encoded[key]}'
	}
	canonical := s3.build_canonical_request(req.method.str(), req.url.all_before('?'),
		pairs.join('&'), headers, fields['SignedHeaders'], if presigned {
			'UNSIGNED-PAYLOAD'
		} else {
			payload
		})
	signing_scope := scope[1..].join('/')
	to_sign := 'AWS4-HMAC-SHA256\n${date}\n${signing_scope}\n${s3.sha256_hex(canonical.bytes())}'
	expected := s3.hmac_sha256(s3.derive_signing_key(credential.secret, scope[1], scope[2], 's3'),
		to_sign.bytes()).hex()
	if !hmac.equal(expected.bytes(), fields['Signature'].bytes()) {
		return error('invalid signature')
	}
	return credential.user
}
