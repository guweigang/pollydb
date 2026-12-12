module main

import os
import pollymeta
import toml

struct S3ApiCredential {
	user   string
	secret string
}

struct S3ApiCredentialFile {
	user string
	path string
}

fn read_s3_api_credentials(path string) !map[string]S3ApiCredentialFile {
	doc := toml.parse_file(path)!
	tables := toml.ast_to_any(doc.ast.table).as_map()
	entries := tables['credentials'] or { return error('expected [[credentials]] in the S3 credentials file') }
	if tables.len == 1 {
		if entries is []toml.Any {
			return parse_s3_api_credentials(entries, os.dir(path))
		}
	}
	return error('expected [[credentials]] in the S3 credentials file')
}

fn parse_s3_api_credentials(entries []toml.Any, base string) !map[string]S3ApiCredentialFile {
	mut credentials := map[string]S3ApiCredentialFile{}
	for entry in entries {
		if entry !is map[string]toml.Any {
			return error('each S3 credential requires access_key_id, user and secret_file')
		}
		if entry.len != 3 {
			return error('each S3 credential requires access_key_id, user and secret_file')
		}
		access := config_string(entry['access_key_id'] or { return error('missing access_key_id') }, 'access_key_id')!
		user := config_string(entry['user'] or { return error('missing user') }, 'user')!
		secret_path := config_string(entry['secret_file'] or { return error('missing secret_file') }, 'secret_file')!
		if access == '' || access.contains_any('/, \r\n\t') || access in credentials
			|| !pollymeta.valid_database_name(user) || secret_path == '' {
			return error('invalid or duplicate S3 credential')
		}
		credentials[access] = S3ApiCredentialFile{
			user: user
			path: resolve_daemon_path(base, secret_path)
		}
	}
	return credentials
}

fn read_s3_api_secret(path string) !string {
	if !os.is_file(path) || os.file_size(path) > 4096 {
		return error('invalid S3 secret file')
	}
	secret := os.read_file(path)!.trim_right('\r\n')
	if secret == '' || secret.contains_any('\r\n\x00') {
		return error('invalid S3 secret')
	}
	return secret
}

fn (api S3ApiHandler) credential(access string) !S3ApiCredential {
	if api.config.credentials_file != '' {
		entries := read_s3_api_credentials(api.config.credentials_file)!
		entry := entries[access] or { return error('unknown S3 access key') }
		return S3ApiCredential{ user: entry.user, secret: read_s3_api_secret(entry.path)! }
	}
	if access != api.config.access_key_id || api.secret == '' {
		return error('unknown S3 access key')
	}
	return S3ApiCredential{ user: api.config.user, secret: api.secret }
}
