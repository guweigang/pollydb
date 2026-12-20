module main

import os
import os.filelock
import sync
import pollymeta
import storage
import toml

// Unlike [s3] this selects only the content store of a local repository.
fn read_blob_store_config(value toml.Any, base string) !S3Options {
	if value !is map[string]toml.Any { return error('blob_store must be a table') }
	mut backend := ''
	mut bucket := ''
	mut prefix := ''
	mut options := S3Options{}
	for field, item in value {
		if field in ['migration', 'gc'] {
			if field == 'gc' && 'gc_grace_seconds' in value && item is map[string]toml.Any && 'grace_seconds' in item {
				return error('duplicate GC grace period')
			}
			read_blob_job(field, item, mut options.jobs)!
			continue
		}
		if field in ['cache_max_bytes', 'gc_grace_seconds'] {
			if item !is int && item !is i64 {
				return error('blob_store.' + field + ' must be an integer')
			}
			n := item.i64()
			if n <= 0 { return error('blob_store.' + field + ' must be positive') }
			if field == 'cache_max_bytes' {
				options.cache_max_bytes = n
			} else {
				options.jobs.grace = n
			}
			continue
		}
		if field == 'databases' {
			if item !is []toml.Any { return error('blob_store.databases requires a list of names') }
			for entry in item {
				name := config_string(entry, 'blob_store.databases entry')!
				if !pollymeta.valid_database_name(name) || name in options.selector {
					return error('invalid or duplicate blob_store database')
				}
				options.selector << name
			}
			if options.selector.len == 0 { return error('empty blob_store.databases') }
			continue
		}
		text := config_string(item, 'blob_store.' + field)!
		match field {
			'backend' { backend = text }
			'bucket' { bucket = text }
			'prefix' { prefix = text }
			'managed_prefix' {
				if !pollymeta.valid_database_name(text) { return error('managed_prefix requires one directory name') }
				options.managed_prefix = text
			}
			'uri' { options.uri = text }
			'region' { options.region = text }
			'endpoint' { options.endpoint = text }
			'cache_dir' {
				if text == '' { return error('empty blob_store.cache_dir') }
				options.cache_dir = resolve_daemon_path(base, text)
			}
			else { return error('unknown blob_store field ' + field) }
		}
	}
	if backend == 'local' && value.len == 1 { return options }
	if backend != 's3' || options.region == '' {
		return error('blob_store requires backend="local" alone or backend="s3" with a region')
	}
	if 'cache_max_bytes' in value && options.cache_dir == '' {
		return error('cache_max_bytes requires cache_dir')
	}
	if options.uri != '' {
		if bucket != '' || prefix != '' { return error('choose blob_store.uri or bucket/prefix') }
	} else {
		if bucket == '' || bucket.contains('/') { return error('invalid blob_store.bucket') }
		options.uri = 's3://' + bucket + '/' + prefix.trim('/')
	}
	location := storage.parse_s3_location(options.uri)!
	if options.managed_prefix != '' && location.prefix.all_before('/') == options.managed_prefix {
		return error('managed_prefix must be separate from the existing blob store')
	}
	if options.jobs.gc && (!options.jobs.exclusive || (location.prefix == '' && options.managed_prefix == '')) {
		return error('automatic GC requires a dedicated prefix and exclusive_prefix=true')
	}
	return options
}

fn blob_roots(options DaemonOptions) ![]string {
	config := options.blob_store
	if config.uri == '' { return []string{} }
	if options.discover_from_meta {
		return error('blob_store requires explicit local repositories')
	}
	if options.databases.len == 0 && options.studio.state_dir != '' {
		if config.selector.len > 0 { return error('remove legacy blob_store.databases after attaching repositories') }
		return []
	}
	if options.databases.len == 0 {
		if config.selector.len != 0 || options.engine != .pollytree {
			return error('blob_store requires a local PollyTree database')
		}
		return [options.database]
	}
	if config.jobs.gc && storage.parse_s3_location(config.uri)!.prefix == '' { return error('explicit GC requires a dedicated prefix') }
	mut roots := []string{}
	for db in options.databases {
		if config.selector.len > 0 && !config.selects(db.name) { continue }
		if db.engine != .pollytree || options.s3.selects(db.name) {
			return error('blob_store requires a local PollyTree database: ' + db.name)
		}
		roots << db.location
	}
	if config.selector.len > 0 && roots.len != config.selector.len {
		return error('unknown blob_store database')
	}
	return roots
}

// Every hybrid daemon holds a shared lock until shutdown. Destructive
// maintenance needs every selected root exclusively, acquired without waiting.
fn lock_blob_roots(roots []string, exclusive bool) ![]filelock.FileLock {
	mut locks := []filelock.FileLock{}
	mut ready := false
	defer {
		if !ready {
			for mut guard_file in locks { guard_file.release() }
		}
	}
	mut seen := map[string]bool{}
	for root in roots {
		dir := os.join_path(root, '.pollydb')
		if exclusive && !os.is_file(os.join_path(dir, 'repo.meta')) {
			return error('missing repository: ' + root)
		}
		os.mkdir_all(dir)!
		path := os.join_path(os.real_path(dir), 'blob-maintenance.lock')
		if path in seen { return error('duplicate blob maintenance root') }
		seen[path] = true
		mut file := os.open_append(path)!
		file.close()
		mut guard_file := filelock.new_file(path,
			mode: if exclusive { .exclusive } else { .shared }
		)
		if !guard_file.try_acquire() { return error('blob store busy: ' + root) }
		locks << guard_file
	}
	ready = true
	return locks
}

fn run_blob_maintenance(command string, args []string) ! {
	migrate := command == 'blob-migrate'
	mut config := ''
	mut mounts := []string{}
	mut apply := false
	mut prune := false
	mut exclusive := false
	for i := 0; i < args.len; i++ {
		arg := args[i]
		match arg {
			'--config' {
				i++
				if config != '' || i >= args.len { return error('expected one --config PATH') }
				config = args[i]
			}
			'--db' {
				i++
				if i >= args.len { return error('expected --db NAME=pollytree:PATH') }
				mounts << ['--db', args[i]]
			}
			'--apply' { apply = true }
			'--prune-local' { prune = true }
			'--exclusive-prefix' { exclusive = true }
			else { return error('unknown option: ' + arg) }
		}
	}
	if config == '' || (prune && (!migrate || !apply)) || (exclusive && migrate) {
		return error('invalid blob maintenance options, see pollyd --help')
	}
	if !migrate && apply && !exclusive {
		return error('blob-gc --apply requires --exclusive-prefix confirming all repositories sharing the prefix are included')
	}
	mut options := ['--config', config]
	options << mounts
	opts := parse_daemon_options(options)!
	roots := blob_roots(opts)!
	if roots.len == 0 { return error('maintenance requires explicit S3 blob_store databases') }
	for root in roots {
		if !os.is_file(os.join_path(root, '.pollydb', 'repo.meta')) {
			return error('missing repository: ' + root)
		}
	}
	mut locks := lock_blob_roots(roots, apply)!
	defer {
		for mut guard_file in locks { guard_file.release() }
	}
	store := opts.blob_store.object_store()!
	if migrate {
		storage.migrate_blobs(roots, store, apply, prune)!
	} else {
		storage.collect_blobs(roots, store, opts.blob_store.jobs.grace, apply)!
	}
}

fn read_blob_job(section string, item toml.Any, mut jobs storage.BlobMaintenanceOptions) ! {
	if item !is map[string]toml.Any { return error('expected blob_store.' + section + ' table') }
	for field, value in item {
		key := section + '.' + field
		if value is bool {
			match key {
				'migration.enabled' { jobs.migrate = value }
				'migration.prune_local' { jobs.prune = value }
				'gc.enabled' { jobs.gc = value }
				'gc.exclusive_prefix' { jobs.exclusive = value }
				else { return error('invalid boolean blob_store.' + key) }
			}
			continue
		}
		if value !is int && value !is i64 { return error('invalid blob_store.' + key) }
		n := value.i64()
		if n < 1 || n > 2147483647 {
			return error('invalid positive integer for blob_store.' + key)
		}
		match key {
			'migration.concurrency' {
				if n > 16 { return error('migration concurrency exceeds 16') }
				jobs.concurrency = int(n)
			}
			'migration.max_bytes_per_second' { jobs.rate = n }
			'migration.prune_after_seconds' { jobs.prune_after = n }
			'gc.interval_seconds' { jobs.interval = n }
			'gc.grace_seconds' { jobs.grace = n }
			'gc.quarantine_seconds' { jobs.quarantine = n }
			'gc.batch_size' { jobs.batch = int(n) }
			else { return error('invalid integer blob_store.' + key) }
		}
	}
}

// Hold maintenance locks for the lifetime of the named server. Only verified
// Meta bindings can opt into this sibling prefix, never a request parameter.
@[heap]
struct ManagedBlobs {
	config S3Options
	mutex &sync.Mutex = sync.new_mutex()
mut:
	locks []filelock.FileLock
}

fn (mgr &ManagedBlobs) namespace(local_only bool) !string {
	if local_only || mgr.config.managed_prefix == '' { return 'local' }
	loc := storage.parse_s3_location(mgr.config.uri)!
	return 's3://' + loc.bucket + '/' + mgr.config.managed_prefix + '/'
}

fn (mgr &ManagedBlobs) mount(entry pollymeta.Database) ! {
	cfg := mgr.config
	if entry.blob_binding == 'local' { return }
	if entry.blob_binding == '' && (cfg.managed_prefix == '' || os.exists(os.join_path(entry.location,'.pollydb','local-blobs'))) { return }
	if cfg.uri == '' { return error('missing S3 configuration for bound database') }
	location := storage.parse_s3_location(cfg.uri)!
	mut uri := 's3://' + location.bucket + '/' + cfg.managed_prefix + '/' + entry.id
	if entry.blob_binding != '' {
		bound := storage.parse_s3_location(entry.blob_binding)!
		if bound.bucket != location.bucket || (bound.prefix.all_before('/') == cfg.managed_prefix && bound.prefix != cfg.managed_prefix+'/'+entry.id) {
			return error('incompatible S3 database namespace')
		}
		uri = entry.blob_binding
	}
	child := S3Options{ ...cfg, uri: uri }
	mut locks := lock_blob_roots([entry.location], cfg.jobs.exclusive || cfg.jobs.migrate)!
	mut retained := false
	defer {
		if !retained {
			for mut file in locks { file.release() }
		}
	}
	storage.mount_blob_s3(entry.location, child.object_store()!, cfg.cache_dir, cfg.cache_max_bytes)!
	storage.start_blob_jobs([entry.location], cfg.jobs)!
	mut guard := mgr.mutex
	guard.@lock()
	mut manager := mgr
	manager.locks << locks
	retained = true
	guard.unlock()
}
