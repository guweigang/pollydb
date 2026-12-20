module main

import os
import pollymeta
import storage

// A local operator can enroll arbitrary paths only while the daemon is down.
// Remote administrators can mount only operator-provisioned directories.
fn bind_repository(args []string) ! {
	if (args[0] == 'attach' && args.len !in [2, 3, 4]) || (args[0] == 'detach' && args.len != 2) {
		return error('usage: pollyd attach NAME [PATH [s3://bucket/prefix]] or pollyd detach NAME')
	}
	mut registry := pollymeta.open_default()!
	mut guard := registry.lock_daemon()!
	defer { registry.unlock_daemon(mut guard) }
	name := args[1]
	if args.len > 2 {
		entry := registry.attach_repository(name, args[2], args[3] or { 'local' }, 'local operator')!
		println('attached ${name} oid=${entry.pg_oid}')
		return
	}
	entry := registry.databases()!.filter(it.name == name)[0] or { return error('unknown database') }
	if args[0] == 'attach' { storage.repository_metrics(entry.location)! }
	registry.change_managed(entry, args[0], '', 'local operator')!
}

fn (service InstanceService) bind(action string, name string, actor string, oid string) ! {
	if !pollymeta.valid_database_name(name) || name in service.mounts.entries {
		return error('invalid name')
	}
	all := service.entries()!
	if name !in all && action in ['attach', 'adopt'] && oid == '' {
		root := os.join_path(service.registry.root, 'attachments', name)
		if os.real_path(root) != root || os.is_link(os.join_path(root, '.pollydb')) {
			return error('invalid attachment path')
		}
		service.registry.attach_repository(name, root, 'local', actor)!
		return
	}
	entry := all[name] or { return error('unknown database') }
	if action == 'adopt' || (oid != '' && entry.pg_oid.str() != oid) {
		return error('stale database')
	}
	if action == 'attach' {
		if entry.state != 'detached' { return error('expected detached database') }
		storage.repository_metrics(entry.location)!
		if storage.current_blob_policy(entry.location) == none { service.manager.mount(entry)! }
	}
	service.registry.change_managed(entry, action, '', actor)!
}
