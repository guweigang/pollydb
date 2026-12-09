module pollybackup

import json2
import os
import pollymeta
import pollypg
import rand
import storage
import time

pub const jobs_dir = '.backup-jobs'
pub const memory_dir = '.restore-memory'
pub const maintenance_image = 'postgres'

pub type MemoryCapture = fn (pollymeta.Database, string) !

struct Manifest {
	version     int
	captured_at string
	stores      []Store
}

struct Store {
	id     string
	engine string
	name   string
}

pub fn private_directory(path string) ! {
	os.mkdir(path, mode: 0o700)!
}

pub fn valid_job(value string) bool {
	return value.len == 36 && value.bytes().all((it >= `0` && it <= `9`) || (it >= `a` && it <= `f`) || it == `-`)
}

fn safe_component(value string) bool {
	return value != '' && value !in ['.', '..'] && !value.contains_any('/\\:') && !value.contains('\x00')
}

fn store_id(value string) bool {
	return valid_job(value) || (value.len == 64 && value.bytes().all((it >= `0` && it <= `9`) || (it >= `a` && it <= `f`)))
}

pub fn capture(registry pollymeta.Registry, payload string, save_memory MemoryCapture) ! {
	private_directory(payload)!
	registry.with_backup_registry(fn [registry, payload, save_memory] (entries []pollymeta.Database) ! {
		mut repos := [registry.root]
		mut files := []string{}
		for entry in entries {
			if entry.engine == 'memory' {
				continue
			}
			if !os.exists(entry.location) {
				if entry.state == 'open' {
					return error('database storage is missing for ${entry.name}')
				}
				continue
			}
			match entry.engine {
				'pollytree' { repos << entry.location }
				'file' { files << entry.location }
				else { return error('unsupported engine in Meta: ${entry.engine}') }
			}
		}
		storage.with_backup_sources(repos.sorted(), files.sorted(), fn [registry, entries, payload, save_memory] () ! {
			capture_locked(registry, entries, payload, save_memory)!
		})!
	})!
}

fn capture_locked(registry pollymeta.Registry, entries []pollymeta.Database, payload string, save_memory MemoryCapture) ! {
	captured_at := time.utc().format_rfc3339()
	instance := os.join_path(payload, 'instance')
	private_directory(instance)!
	copy_repository(registry.root, instance)!
	mut stores := []Store{}
	save_memory(pollymeta.Database{}, os.join_path(instance, memory_dir, maintenance_image))!
	for entry in entries {
		if !store_id(entry.id) {
			return error('invalid database identity in Meta')
		}
		if entry.engine == 'memory' {
			if entry.state == 'open' && entry.name != '' {
				save_memory(entry, os.join_path(instance, memory_dir, entry.id))!
				stores << Store{ id: entry.id, engine: entry.engine }
			}
			continue
		}
		if !os.exists(entry.location) {
			continue
		}
		name := os.base(entry.location)
		if !safe_component(name) {
			return error('invalid database store name in Meta')
		}
		store := Store{ id: entry.id, engine: entry.engine, name: name }
		target := store.location(instance)
		os.mkdir_all(os.dir(target))!
		match entry.engine {
			'pollytree' { copy_repository(entry.location, target)! }
			'file' { storage.copy_backup_file(entry.location, target)! }
			else { return error('unsupported engine in Meta: ${entry.engine}') }
		}
		stores << store
	}
	os.write_file(os.join_path(payload, 'manifest.json'), json2.encode(Manifest{
		version:     1
		captured_at: captured_at
		stores:      stores
	}))!
}

fn (store Store) location(root string) string {
	return os.join_path(root, 'managed', store.id, store.name)
}

fn copy_repository(source string, destination string) ! {
	copy_tree(os.join_path(source, '.pollydb'), os.join_path(destination, '.pollydb'))!
}

fn copy_tree(source string, destination string) ! {
	if os.is_link(source) {
		return error('repository contains a symbolic link: ${source}')
	}
	if os.is_dir(source) {
		os.mkdir_all(destination)!
		for name in os.ls(source)! {
			// Closing the same lock inode via a different descriptor can release
			// a process-scoped POSIX lock.
			if !name.ends_with('.lock') {
				copy_tree(os.join_path(source, name), os.join_path(destination, name))!
			}
		}
	} else if os.is_file(source) {
		os.cp(source, destination)!
	} else {
		return error('repository contains a missing or unsupported file: ${source}')
	}
}

pub fn create(registry pollymeta.Registry, archive string, passphrase string) ! {
	if !registry.backup_daemon_running() {
		return error('backup create requires the source pollyd to be running in Meta mode')
	}
	path := os.abs_path(archive)
	if os.exists(path) || os.is_link(path) || !os.is_dir(os.dir(path)) {
		return error('backup requires a new archive file in an existing directory')
	}
	jobs := os.join_path(registry.root, jobs_dir)
	if !os.is_dir(jobs) || os.is_link(jobs) {
		return error('the running pollyd has no instance backup service')
	}
	job := os.join_path(jobs, rand.uuid_v4())
	private_directory(job)!
	defer { os.rmdir_all(job) or {} }
	os.write_file(os.join_path(job, 'request'), '')!
	for !os.exists(os.join_path(job, 'ready')) {
		if os.is_file(os.join_path(job, 'failed')) {
			detail := os.read_file(os.join_path(job, 'error')) or { 'could not capture backup snapshot' }
			return error(detail)
		}
		if !registry.backup_daemon_running() {
			return error('pollyd exited before the backup snapshot was captured')
		}
		time.sleep(100 * time.millisecond)
	}
	temporary := os.join_path(os.dir(path), '.polly-backup-${rand.uuid_v4()}')
	defer { os.rm(temporary) or {} }
	pollypg.instance_archive(false, os.join_path(job, 'payload'), temporary, passphrase)!
	os.link(temporary, path)!
}

pub fn restore(archive string, destination string, passphrase string) ! {
	path := os.abs_path(destination)
	parent := os.real_path(os.dir(path))
	target := os.join_path(parent, os.base(path))
	if os.exists(target) || os.is_link(target) || !os.is_dir(parent) {
		return error('backup restore requires a new Meta directory in an existing parent')
	}
	staging := os.join_path(parent, '.polly-restore-${rand.uuid_v4()}')
	private_directory(staging)!
	defer { os.rmdir_all(staging) or {} }
	pollypg.instance_archive(true, os.abs_path(archive), staging, passphrase)!
	instance := os.join_path(staging, 'instance')
	manifest := json2.decode[Manifest](os.read_file(os.join_path(staging, 'manifest.json'))!)!
	if manifest.version != 1 || !os.is_file(os.join_path(instance, '.pollydb', 'repo.meta')) {
		return error('missing Meta repository or unsupported backup manifest')
	}
	$if !windows {
		os.chmod(instance, 0o700)!
	}
	registry := pollymeta.Registry{ root: instance }
	mut locations := map[string]string{}
	registry.with_backup_registry(fn [manifest, instance, target, mut locations] (entries []pollymeta.Database) ! {
		validate_stores(manifest.stores, entries, instance, target, mut locations)!
	})!
	registry.relocate_backup(locations)!
	if os.exists(target) || os.is_link(target) {
		return error('restore destination already exists')
	}
	os.rename_dir(instance, target)!
}

fn validate_stores(stores []Store, entries []pollymeta.Database, instance string, target string, mut locations map[string]string) ! {
	mut recorded := map[string]Store{}
	for store in stores {
		if !store_id(store.id) || store.id in recorded {
			return error('invalid or duplicate database identity in archive')
		}
		recorded[store.id] = store
	}
	storage.open_memory_backup(os.join_path(instance, memory_dir, maintenance_image))!
	for entry in entries {
		store := recorded[entry.id] or {
			if entry.state == 'open' && (entry.engine != 'memory' || entry.name != '') {
				return error('missing database in backup manifest: ${entry.id}')
			}
			continue
		}
		recorded.delete(entry.id)
		if store.engine != entry.engine {
			return error('database engine disagrees with backed up Meta')
		}
		if store.engine == 'memory' {
			storage.open_memory_backup(os.join_path(instance, memory_dir, store.id))!
			continue
		}
		if !safe_component(store.name) {
			return error('invalid database store name in manifest')
		}
		source := store.location(instance)
		match store.engine {
			'pollytree' {
				mut db := storage.open_database(source, entry.default_branch)!
				db.close_without_checkpoint()
			}
			'file' {
				mut db := storage.open_file_database(source)!
				db.begin(db.default_branch)!
			}
			else { return error('unsupported engine in manifest: ${store.engine}') }
		}
		locations[entry.id] = store.location(target)
	}
	if recorded.len != 0 {
		return error('backup contains unregistered databases')
	}
}
