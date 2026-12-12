module main

import crypto.sha256
import os
import pollymeta
import pollysql
import storage
import vsql

struct S3Mount {
	repository storage.S3MountedRepository
	entry      pollymeta.Database
}

fn (config S3Options) object_store() !storage.AwsS3Store {
	return storage.AwsS3Store.new(config.uri, config.region, storage.AwsS3Credentials{
		access_key_id:     os.getenv('AWS_ACCESS_KEY_ID')
		secret_access_key: os.getenv('AWS_SECRET_ACCESS_KEY')
		session_token:     os.getenv('AWS_SESSION_TOKEN')
	}, config.endpoint)
}

fn run_s3_import(args []string) ! {
	mut options := []string{}
	mut name := ''
	mut source := ''
	mut index := 0
	for index < args.len {
		arg := args[index]
		index++
		if arg !in ['--database', '--from'] {
			options << arg
			continue
		}
		if index == args.len || args[index].starts_with('--') {
			return error('${arg} requires a value')
		}
		if arg == '--database' {
			name = args[index]
		} else {
			source = args[index]
		}
		index++
	}
	if !pollymeta.valid_database_name(name) || name == pollymeta.maintenance_database || source == '' {
		return error('s3-import requires --database NAME and --from REPOSITORY')
	}
	registry := pollymeta.open_default()!
	if registry.is_system_database(source) {
		return error('s3-import cannot copy the system Meta database')
	}
	config := parse_daemon_options(options)!.s3
	mut store := config.object_store()!
	id := storage.import_s3_repository(mut store, name, os.abs_path(source))!
	println('Imported ${name} to S3 repository ${id}')
}

fn load_s3_mounts(config S3Options, named []NamedDatabase, registry pollymeta.Registry) !map[string]S3Mount {
	mut mounts := map[string]S3Mount{}
	if config.selector.len == 0 {
		return mounts
	}
	mut store := config.object_store() or {
		eprintln('pollyd: cannot open S3 storage: ${err}')
		return mounts
	}
	names := if named.len > 0 {
		named.filter(it.engine == .pollytree && config.selects(it.name)).map(it.name)
	} else if config.selector == ['*'] {
		store.list_databases() or {
			eprintln('pollyd: cannot discover S3 databases: ${err}')
			return mounts
		}
	} else {
		config.selector.clone()
	}
	location := storage.parse_s3_location(config.uri)!
	base := 's3://${location.bucket}' + if location.prefix == '' {
		''
	} else {
		'/${location.prefix}'
	}
	cache := os.join_path(config.cache_dir, sha256.hexhash('${base}\x00${config.endpoint}'))
	registered := if named.len == 0 { registry.connectable_databases()! } else { map[string]pollymeta.Database{} }
	for name in names {
		if entry := registered[name] {
			if entry.is_s3_managed_bucket() {
				continue
			}
		}
		root := storage.restore_s3_repository(mut store, name, cache) or {
			eprintln('pollyd: cannot restore S3 database ${name}: ${err}')
			continue
		}
		branch := detect_default_branch(root)
		repository_id := os.base(os.dir(root))
		entry := registry.register_s3(name, '${base}/repos/${repository_id}', branch) or {
			eprintln('pollyd: cannot register S3 database ${name}: ${err}')
			continue
		}
		mounts[name] = S3Mount{storage.S3MountedRepository.new(repository_id, cache, store)!, entry}
	}
	return mounts
}

fn (mount S3Mount) open(actor string) !&vsql.Connection {
	mut repository := mount.repository
	return pollysql.open_s3(mut repository, actor)
}

fn (config S3Options) bucket_backend_root() !string {
	location := storage.parse_s3_location(config.uri)!
	return 's3://' + location.bucket + if location.prefix == '' { '' } else { '/${location.prefix}' }
}

// The Meta binding for an API-created bucket contains its stable repository ID.
fn (config S3Options) managed_bucket_mount(entry pollymeta.Database) !S3Mount {
	base := config.bucket_backend_root()!
	id := os.base(entry.location)
	if !entry.is_s3_managed_bucket() || entry.location != '${base}/repos/${id}' {
		return error('bucket is not in the configured S3 backend')
	}
	cache := os.join_path(config.cache_dir, sha256.hexhash('${base}\x00${config.endpoint}'))
	return S3Mount{storage.S3MountedRepository.new(id, cache, config.object_store()!)!, entry}
}
