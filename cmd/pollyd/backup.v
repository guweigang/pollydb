module main

import os
import pollybackup
import pollymeta
import rand
import storage
import sync
import time

fn restore_daemon_memory(mut catalog DaemonCatalog) !bool {
	path := os.join_path(catalog.registry.root, pollybackup.memory_dir)
	if !os.exists(path) {
		return false
	}
	catalog.maintenance = storage.open_memory_backup(os.join_path(path,
		pollybackup.maintenance_image))!
	for entry in catalog.registry.databases()! {
		if entry.engine == 'memory' && entry.state == 'open' && entry.name != '' {
			store := storage.open_memory_backup(os.join_path(path, entry.id))!
			catalog.memory[entry.name] = LiveDatabase{ entry: entry, store: store }
		}
	}
	return true
}

fn consume_daemon_memory(registry pollymeta.Registry) ! {
	path := os.join_path(registry.root, pollybackup.memory_dir)
	used := os.join_path(registry.root, '.consumed-memory-${rand.uuid_v4()}')
	os.rename_dir(path, used)!
	os.rmdir_all(used) or { eprintln('pollyd: cannot remove consumed memory snapshot: ${err}') }
}

fn start_backup_service(mut catalog DaemonCatalog, gate &sync.RwMutex) ! {
	jobs := os.join_path(catalog.registry.root, pollybackup.jobs_dir)
	if os.is_link(jobs) {
		return error('backup jobs directory must be a local directory')
	}
	if os.is_dir(jobs) {
		// Discard jobs interrupted by a previous daemon exit before accepting new ones.
		os.rmdir_all(jobs)!
	}
	pollybackup.private_directory(jobs)!
	spawn serve_backup_jobs(mut catalog, gate, jobs)
}

fn serve_backup_jobs(mut catalog DaemonCatalog, gate &sync.RwMutex, jobs string) {
	for {
		for name in os.ls(jobs) or { []string{} } {
			if !pollybackup.valid_job(name) {
				continue
			}
			job := os.join_path(jobs, name)
			if os.is_link(job) || !os.is_file(os.join_path(job, 'request')) {
				continue
			}
			running := os.join_path(job, 'running')
			os.rename(os.join_path(job, 'request'), running) or { continue }
			capture_daemon(mut catalog, gate, os.join_path(job, 'payload')) or {
				os.write_file(os.join_path(job, 'error'), err.msg()) or {}
				os.rename(running, os.join_path(job, 'failed')) or {}
				continue
			}
			os.rename(running, os.join_path(job, 'ready')) or {}
		}
		time.sleep(100 * time.millisecond)
	}
}

fn capture_daemon(mut catalog DaemonCatalog, gate &sync.RwMutex, payload string) ! {
	mut requests := gate
	requests.@lock()
	defer { requests.unlock() }
	registry := catalog.registry
	pollybackup.capture(registry, payload, fn [mut catalog] (entry pollymeta.Database, output string) ! {
		if entry.id == '' {
			mut store := catalog.maintenance
			store.save_memory_backup(output)!
		} else {
			live := catalog.local_database(entry.name) or {
				return error('memory database is missing from the running daemon: ${entry.name}')
			}
			if live.entry.id != entry.id {
				return error('memory database identity disagrees with Meta')
			}
			mut store := live.store
			store.save_memory_backup(output)!
		}
	})!
}
