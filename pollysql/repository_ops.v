module pollysql

import encoding.base64
import net.urllib
import os
import pollyhub
import pollylink
import pollymeta
import storage
import time
import vsql

fn (mut backend PollyBackend) apply_repository_statement(mut db storage.PersistentDatabase, change vsql.BranchChange) ! {
	head := storage.Branch{ name: backend.branch, commit_cid: change.target_commit }
	match change.action {
		.revert_commit, .pick_commit {
			revert := change.action == .revert_commit
			message := if revert {
				'revert ${change.source_commit}'
			} else {
				'cherry-pick ${change.source_commit}'
			}
			db.replay_branch_commit(head, change.source_commit, revert, storage.CommitMeta{
				author:    if backend.actor == '' { 'sql' } else { backend.actor }
				message:   backend.commit_message or { message }
				timestamp: time.now().unix()
			})!
		}
		.amend_commit { db.amend_branch_message(head, change.argument)! }
		.rebase_branch {
			db.rebase_linear_branch(storage.Branch{ name: change.source, commit_cid: change.source_commit },
				storage.Branch{ name: change.target, commit_cid: change.target_commit })!
		}
		.create_tag, .drop_tag { db.change_tag(change.target, change.source_commit)! }
		.create_from_tag {
			refs := storage.read_repository_references(backend.root_dir)!
			cid := refs.tags[change.source] or {
				return error_with_code('unknown tag: ${change.source}', 42704)
			}
			db.create_branch_at_commit(change.target, cid)!
		}
		.create_remote {
			mut remote := storage.RepositoryRemote{
				location:   change.argument
				repository: change.source
			}
			if change.local_remote {
				entry := lookup_repository_database(change.source)!
				remote = storage.RepositoryRemote{ location: entry.connection_name, local: true }
			} else {
				url := urllib.parse(remote.location) or {
					return invalid_remote_url()
				}
				authority := remote.location.all_after('://').all_before('/')
				if url.scheme !in ['http', 'https'] || url.host == '' || authority.contains('@')
					|| url.force_query || url.raw_query != '' || remote.location.contains('#') {
					return invalid_remote_url()
				}
			}
			db.change_remote(change.target, remote)!
		}
		.drop_remote { db.change_remote(change.target, none)! }
		.push_branch, .pull_branch { backend.transfer_branch(change)! }
		.checkpoint { db.checkpoint()! }
		.checkpoint_data { db.checkpoint_mode(.data_only)! }
		.rebuild_indexes {
			db.rebuild_indexes_at_branch(backend.branch, [], storage.ChunkConfig.default())!
		}
		.refresh_indexes { db.refresh_index_snapshots()! }
		.import_catalog {
			decoded := base64.decode(change.argument)
			if decoded.len == 0 || base64.encode(decoded) != change.argument {
				return error_with_code('expected a repository catalog in standard base64', 22023)
			}
			db.import_repository_catalog(backend.branch, decoded)!
		}
		else { return error('unknown repository operation') }
	}
}

fn invalid_remote_url() IError {
	return error_with_code('expected an HTTP(S) endpoint without credentials, query or fragment', 22023)
}

fn lookup_repository_database(name string) !pollymeta.Database {
	registry := pollymeta.open_default()!
	for entry in registry.databases()! {
		if entry.connection_name == name && entry.engine == 'pollytree' {
			return entry
		}
	}
	return error_with_code('unknown pollytree database: ${name}', 42704)
}

fn (backend PollyBackend) transfer_branch(change vsql.BranchChange) ! {
	refs := storage.read_repository_references(backend.root_dir)!
	remote := refs.remotes[change.target] or {
		return error_with_code('unknown remote: ${change.target}', 42704)
	}
	push := change.action == .push_branch
	if remote.local {
		if change.argument != '' && !change.catalog_review {
			return error_with_code('database remotes do not take an HTTP token', 22023)
		}
		peer := lookup_repository_database(remote.location)!
		if peer.is_s3() {
			return error_with_code('external branch synchronization is not supported for S3 databases yet',
				vsql.sqlstate_to_int('0A000'))
		}
		if os.real_path(peer.location) == backend.root_dir {
			return error_with_code('synchronization requires distinct repositories', 22023)
		}
		if backend.managed_authorization {
			backend.connection.authorize_peer_access(peer.connection_name, vsql.SqlAccess{
				level:     .admin
				head:      if push { .direct } else { .observe }
				branch:    change.peer
				operation: if push { 'push_destination' } else { 'pull_source' }
			})!
		} else {
			governance := pollyhub.load_governance(peer.location)!
			if governance.tokens.len > 0 || governance.memberships.len > 0
				|| governance.policies.len > 0 || governance.branch_policies.len > 0 {
				return error_with_code('a governed peer requires an authenticated HTTP remote', 42501)
			}
		}
		mut local := storage.PersistentRepository.open_default(backend.root_dir, backend.default_branch)!
		defer { local.close_without_checkpoint() }
		mut other := storage.PersistentRepository.open_default(peer.location, peer.default_branch)!
		defer { other.close_without_checkpoint() }
		if change.catalog_review {
			if push {
				storage.sync_reviewed_catalog(mut local, change.source, mut other, change.peer, change.argument)!
			} else {
				storage.sync_reviewed_catalog(mut other, change.peer, mut local, change.source, change.argument)!
			}
		} else if push {
			storage.sync_branch_fast_forward(mut local, change.source, mut other, change.peer)!
		} else {
			storage.sync_branch_fast_forward(mut other, change.peer, mut local, change.source)!
		}
		return
	}
	if change.catalog_review {
		return error_with_code('catalog review requires a local database remote', 55000)
	}
	mut local := pollylink.open_local_repo(backend.root_dir, backend.default_branch)!
	defer { local.close_without_checkpoint() }
	client := pollylink.Client{
		base_url:   remote.location.trim_right('/')
		repo_name:  remote.repository
		auth_token: change.argument
	}
	if push {
		pollylink.push_branch_fast_forward(mut local, change.source, client, change.peer)!
	} else {
		pollylink.pull_branch_fast_forward(mut local, change.source, client, change.peer)!
	}
}
