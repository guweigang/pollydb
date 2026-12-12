module storage

import net.http
import net.s3
import net.urllib

pub struct S3Location {
pub:
	bucket string
	prefix string
}

pub fn parse_s3_location(uri string) !S3Location {
	if !uri.starts_with('s3://') || uri.contains_any('?#\r\n') {
		return error('expected an s3://bucket[/prefix] URI')
	}
	parts := uri[5..].split_nth('/', 2)
	bucket := parts[0]
	s3.validate_bucket_name(bucket)!
	prefix := if parts.len == 2 { parts[1].trim('/') } else { '' }
	if prefix.split('/').any(it in ['.', '..']) {
		return error('S3 prefix contains a relative path segment')
	}
	return S3Location{bucket, prefix}
}

pub struct AwsS3Credentials {
pub:
	access_key_id     string
	secret_access_key string
	session_token     string
}

pub struct AwsS3Store {
	prefix string
	client s3.Client
}

pub fn AwsS3Store.new(uri string, region string, credentials AwsS3Credentials, local_endpoint ...string) !AwsS3Store {
	location := parse_s3_location(uri)!
	if region == '' || !region.bytes().all(it.is_digit() || (it >= `a` && it <= `z`) || it == `-`) {
		return error('invalid AWS S3 region')
	}
	suffix := if region.starts_with('cn-') { 'amazonaws.com.cn' } else { 'amazonaws.com' }
	override := local_endpoint[0] or { '' }
	if override != '' {
		url := urllib.parse(override)!
		if url.scheme !in ['http', 'https'] || url.hostname() !in ['127.0.0.1', 'localhost', '::1']
			|| override.contains_any('@?#') || url.path !in ['', '/'] {
			return error('S3 endpoint override requires a loopback HTTP or HTTPS origin')
		}
	}
	creds := s3.Credentials{
		access_key_id:     credentials.access_key_id
		secret_access_key: credentials.secret_access_key
		session_token:     credentials.session_token
		region:            region
		bucket:            location.bucket
		endpoint:          if override == '' {
			'https://s3.${region}.${suffix}'
		} else {
			override.trim_right('/')
		}
		insecure_http:     override.starts_with('http://')
	}
	creds.validate()!
	return AwsS3Store{
		prefix: location.prefix
		client: s3.new_client(creds)
	}
}

pub fn (mut store AwsS3Store) get(key string, if_none_match string) !S3ObjectRead {
	mut conditions := map[string]string{}
	if if_none_match != '' {
		conditions['if-none-match'] = if_none_match
	}
	response := store.request(.get, key, [], conditions)!
	return match response.status_code {
		200 {
			S3ObjectRead{ status: .found, etag: response.header.get(.etag) or { '' }, data: response.body.bytes() }
		}
		304 { S3ObjectRead{ status: .not_modified } }
		404 { S3ObjectRead{ status: .missing } }
		else {
			error_with_code('S3 GetObject failed with HTTP ${response.status_code}', response.status_code)
		}
	}
}

pub fn (mut store AwsS3Store) put(key string, data []u8, if_match string) !S3WriteStatus {
	condition := if if_match == '' {
		{
			'if-none-match': '*'
		}
	} else {
		{
			'if-match': if_match
		}
	}
	response := store.request(.put, key, data, condition)!
	return match response.status_code {
		200 { S3WriteStatus.written }
		412 { S3WriteStatus.condition_failed }
		else {
			error_with_code('S3 PutObject failed with HTTP ${response.status_code}', response.status_code)
		}
	}
}

fn (store AwsS3Store) sign(method http.Method, key string, data []u8, conditions map[string]string) !s3.SignedRequest {
	if key == '' || key.starts_with('/') || key.split('/').any(it in ['.', '..']) {
		return error('invalid S3 object key')
	}
	path := s3.build_object_path(store.client.credentials, '', store.object_key(key))!
	return s3.sign_request(store.client.credentials, s3.SignRequest{
		method:        method.str()
		path:          path
		payload_hash:  s3.sha256_hex(data)
		extra_headers: conditions
	})
}

fn (store AwsS3Store) request(method http.Method, key string, data []u8, conditions map[string]string) !http.Response {
	signed := store.sign(method, key, data, conditions)!
	mut headers := http.new_header()
	headers.add_custom_map(signed.headers)!
	// Avoid pooled PUT replays after a lost response. The publisher resolves
	// the original conditional write through HEAD.
	return http.fetch(
		url:                      signed.url
		method:                   method
		header:                   headers
		data:                     data.bytestr()
		allow_redirect:           false
		max_retries:              1
		disable_connection_reuse: method == .put
	)
}

fn (store AwsS3Store) object_key(key string) string {
	return if store.prefix == '' { key } else { '${store.prefix}/${key}' }
}

pub fn (store AwsS3Store) list_databases() ![]string {
	prefix := store.object_key('databases/')
	mut names := map[string]bool{}
	mut seen_tokens := map[string]bool{}
	mut token := ''
	for {
		page := store.client.list(prefix: prefix, delimiter: '/', continuation_token: token)!
		for object in page.objects {
			if !object.key.starts_with(prefix) || !object.key.ends_with('.json') {
				continue
			}
			name := object.key[prefix.len..object.key.len - '.json'.len]
			s3_database_binding_key(name) or { continue }
			names[name] = true
		}
		if !page.is_truncated {
			break
		}
		token = page.next_continuation_token
		if token == '' || token in seen_tokens {
			return error('S3 database listing did not advance to the next page')
		}
		seen_tokens[token] = true
	}
	return names.keys().sorted()
}

fn (store AwsS3Store) list_upload_session_keys(relative_prefix string) ![]string {
	keys := store.list_multipart_keys(relative_prefix)!
	return keys.filter(it.len == relative_prefix.len + 37 && it.ends_with('.json')
		&& it[relative_prefix.len..it.len - 5].bytes().all(is_s3_hex_digit))
}

fn is_s3_hex_digit(value u8) bool {
	return value.is_hex_digit()
}

fn (store AwsS3Store) list_multipart_keys(relative_prefix string) ![]string {
	prefix := store.object_key(relative_prefix)
	mut keys := []string{}
	mut tokens := map[string]bool{}
	mut token := ''
	for {
		page := store.client.list(prefix: prefix, delimiter: '/', continuation_token: token)!
		for object in page.objects {
			if object.key.starts_with(prefix) {
				keys << relative_prefix + object.key[prefix.len..]
			}
		}
		if !page.is_truncated {
			return keys
		}
		token = page.next_continuation_token
		if token == '' || token in tokens {
			return error('S3 multipart listing did not advance')
		}
		tokens[token] = true
	}
	return keys
}

fn (store AwsS3Store) delete_multipart_staging_key(key string) ! {
	response := store.request(.delete, key, [], map[string]string{})!
	if response.status_code !in [200, 204, 404] {
		return error_with_code('S3 staging delete failed with HTTP ${response.status_code}', response.status_code)
	}
}
