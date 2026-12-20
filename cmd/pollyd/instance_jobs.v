module main

import os
import time
import storage
import pollymeta
import json2

// The private Studio state directory is already a trust boundary for PR
// tickets. Claim jobs once, then recheck the live administrator and OID.
struct InstanceJob {
	user        string
	identity    string
	action      string
	database    string
	oid         string
	destination string
	backup      string
	expires     i64
	policy      storage.BlobPolicy
}

struct InstanceItem {
	name    string
	oid     string
	state   string
	managed bool
	metrics storage.RepositoryMetrics
	policy  storage.BlobPolicy
}

struct InstanceResult {
	ok      bool
	items   []InstanceItem
	backups []string
	name    string
	error   string
}

struct InstanceService {
	registry pollymeta.Registry
	dir      string
	mounts   MountedDatabases
	manager  &ManagedBlobs
}

fn (service InstanceService) entries() !map[string]pollymeta.Database {
	mut result := service.mounts.entries.clone()
	for entry in service.registry.databases()! {
		if entry.name == '' || entry.name in result || !service.registry.is_managed_database(entry) {
			continue
		}
		result[entry.name] = entry
	}
	return result
}

fn (service InstanceService) perform(job InstanceJob, key string, backups string) !InstanceResult {
	if job.expires < time.utc().unix() { return error('expired job') }
	user := service.registry.read_security()!.active_user(job.user)!
	if !user.sysadmin || user.pg_oid.str() != job.identity { return error('permission denied') }
	if job.action in ['attach', 'detach', 'adopt'] {
		service.bind(job.action, if job.action == 'adopt' { job.destination } else { job.database }, user.name, job.oid)!
		return InstanceResult{ ok: true }
	}
	all := service.entries()!
	if job.action == 'overview' {
		mut items := []InstanceItem{}
		for name, db in all {
			if db.is_system || db.is_s3() || db.engine != 'pollytree' { continue }
			stats := storage.repository_metrics(db.location) or { storage.RepositoryMetrics{} }
			p := storage.current_blob_policy(db.location) or { storage.BlobPolicy{} }
			items << InstanceItem{name, db.pg_oid.str(), db.state, name !in service.mounts.entries, stats, p}
		}
		items.sort(a.name < b.name)
		available := os.ls(backups)!.filter(hub_commit_id(it) && os.is_file(os.join_path(backups, it, '.pollydb', 'repo.meta')))
		return InstanceResult{ ok: true, items: items, backups: available }
	}
	name := job.destination
	if job.action in ['clone', 'import', 'rename', 'create-local'] {
		if name in all || !pollymeta.valid_database_name(name) || name in ['postgres', 'template0',
			'template1'] {
			return error('invalid destination')
		}
	}
	if job.action == 'create-local' {
		create_studio_database(service.registry, user, service.dir, service.mounts.router.names, name, 'pollytree', service.manager, true)!
		return InstanceResult{ ok: true, name: name }
	}
	entry := all[job.database] or { return error('unknown database') }
	if entry.pg_oid.str() != job.oid || entry.engine != 'pollytree' || entry.is_s3() || entry.is_system {
		return error('stale database')
	}
	if job.action in ['archive', 'delete', 'restore', 'rename'] {
		if job.database in service.mounts.entries || !service.registry.is_managed_database(entry) {
			return error('explicit mount')
		}
		if job.action == 'restore' && !os.is_file(os.join_path(entry.location, '.pollydb', 'repo.meta')) {
			return error('missing repository')
		}
		if job.action == 'restore' && storage.current_blob_policy(entry.location) == none {
			service.manager.mount(entry)!
		}
		service.registry.change_managed(entry, job.action, name, user.name)!
		return InstanceResult{ ok: true }
	}
	if entry.state != 'open' { return error('inactive database') }
	if job.action == 'policy' {
		storage.update_blob_policy(entry.location, job.policy)!
		return InstanceResult{ ok: true }
	}
	if job.action == 'backup' {
		staging := os.join_path(backups, '.' + key)
		defer { if os.is_dir(staging) { os.rmdir_all(staging) or {} } }
		storage.snapshot_repository(entry.location, staging)!
		os.rename_dir(staging, os.join_path(backups, key))!
		return InstanceResult{ ok: true, name: key }
	}
	if job.action in ['clone', 'import'] {
		if job.action == 'import' && !hub_commit_id(job.backup) { return error('invalid backup') }
		source := if job.action == 'clone' {
			entry.location
		} else {
			os.join_path(backups, job.backup)
		}
		// Do the expensive transfer outside the Meta publication lock.
		staging := os.join_path(service.registry.root, '.clone-' + key)
		defer { if os.is_dir(staging) { os.rmdir_all(staging) or {} } }
		storage.snapshot_repository(source, staging)!
		dst := service.registry.create_managed_database_owned(name, 'pollytree', user.id, fn [staging] (path string) ! {
			os.rename_dir(staging, path)!
		},service.manager.namespace(false)!)!
		service.manager.mount(dst)!
		os.mkdir_all(service.dir)!

		return InstanceResult{ ok: true, name: dst.name }
	}
	return error('unsupported operation')
}

fn (service InstanceService) run(input string, output string, backups string) {
	for {
		for file in os.ls(input) or { []string{} } {
			if !file.ends_with('.json') || !hub_commit_id(file.all_before('.')) { continue }
			path := os.join_path(input, file)
			if os.is_link(path) || !os.is_file(path) { continue }
			os.rename(path, path + '.claimed') or { continue }
			raw := os.read_file(path + '.claimed') or { continue }
			job := json2.decode[InstanceJob](raw) or { InstanceJob{} }
			result := service.perform(job, file.all_before('.'), backups) or {
				eprintln('pollyd instance job: ${err}')
				InstanceResult{ error: 'Database operation failed' }
			}
			dest := os.join_path(output, file)
			os.write_file(dest + '.tmp', json2.encode(result)) or { continue }
			os.rename(dest + '.tmp', dest) or { continue }
			os.rm(path + '.claimed') or {}
		}
		time.sleep(200 * time.millisecond)
	}
}

fn (service InstanceService) start() ! {
	root := os.dir(service.dir)
	input := os.join_path(root, 'instance-in')
	output := os.join_path(root, 'instance-out')
	backups := os.join_path(root, 'database-backups')
	for path in [input, output, backups] {
		if os.is_link(path) { return error('linked management directory') }
		os.mkdir_all(path, mode: 0o700)!
	}
	// Never replay a claimed operation after an interrupted publication.
	for file in os.ls(input)! {
		if file.ends_with('.json.claimed') && hub_commit_id(file.all_before('.')) {
			id := file.all_before('.')
			dest := os.join_path(output, id + '.json')
			if !os.exists(dest) {
				os.write_file(dest, json2.encode(InstanceResult{ error: 'Interrupted. Verify database state before retrying.' }))!
			}
			os.rm(os.join_path(input, file)) or {}
		}
	}
	spawn service.run(input, output, backups)
}
