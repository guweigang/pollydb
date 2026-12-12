module main

import pollymeta
import storage
import time

fn (api S3ApiHandler) sweep_multipart_uploads() {
	for {
		time.sleep(api.config.multipart_gc_interval_seconds * time.second)
		entries := if api.discover {
			api.registry.connectable_databases() or {
				eprintln('pollyd S3 multipart sweep: database registry unavailable')
				continue
			}
		} else {
			api.entries
		}
		for name, entry in entries {
			if api.exposes(name, entry) {
				api.sweep_multipart_database(name, entry)
			}
		}
	}
}

fn (api S3ApiHandler) sweep_multipart_database(name string, entry pollymeta.Database) {
	if mut gate := api.gate {
		gate.rlock()
		defer { gate.runlock() }
		api.sweep_multipart_storage(name, entry)
		return
	}
	api.sweep_multipart_storage(name, entry)
}

fn (api S3ApiHandler) sweep_multipart_storage(name string, entry pollymeta.Database) {
	mounted := api.bucket_mount(name, entry) or {
		eprintln('pollyd S3 multipart sweep: bucket backend unavailable for ${name}')
		return
	}
	remote := if mounted.entry.id != '' {
		?storage.S3MountedRepository(mounted.repository)
	} else {
		none
	}
	mut repository := storage.S3MultipartRepository.new(entry.location, remote)
	repository.sweep_multipart_uploads() or {
		eprintln('pollyd S3 multipart sweep for ${name}: ${err}')
	}
}
