module storage

import json2
import os

pub struct RepositoryRemote {
pub:
	location   string
	local      bool
	repository string
}

pub struct RepositoryReferences {
pub mut:
	tags    map[string]string
	remotes map[string]RepositoryRemote
}

fn repository_references_path(root string) string {
	return os.join_path(repository_layout_dir(root), 'refs.json')
}

pub fn read_repository_references(root string) !RepositoryReferences {
	path := repository_references_path(root)
	if !os.exists(path) {
		return RepositoryReferences{}
	}
	return json2.decode[RepositoryReferences](os.read_file(path)!)
}

pub fn (mut database PersistentDatabase) change_tag(name string, cid string) ! {
	if !valid_branch_name(name) {
		return error_with_code('invalid tag name: ${name}', 22023)
	}
	if cid != '' {
		database.repository_commit(cid)!
	}
	mut guard := acquire_repository_io(database.root_dir)!
	defer {
		release_repository_io(mut guard)
	}
	mut refs := read_repository_references(database.root_dir)!
	if cid != '' {
		if name in refs.tags {
			return error_with_code('tag already exists: ${name}', 42710)
		}
		refs.tags[name] = cid
	} else {
		if name !in refs.tags {
			return error_with_code('unknown tag: ${name}', 42704)
		}
		refs.tags.delete(name)
	}
	atomic_write_bytes(repository_references_path(database.root_dir), json2.encode(refs).bytes())!
}

pub fn (database PersistentDatabase) change_remote(name string, remote ?RepositoryRemote) ! {
	if !valid_branch_name(name) {
		return error_with_code('invalid remote name: ${name}', 22023)
	}
	mut guard := acquire_repository_io(database.root_dir)!
	defer {
		release_repository_io(mut guard)
	}
	mut refs := read_repository_references(database.root_dir)!
	if value := remote {
		if name in refs.remotes {
			return error_with_code('remote already exists: ${name}', 42710)
		}
		refs.remotes[name] = value
	} else {
		if name !in refs.remotes {
			return error_with_code('unknown remote: ${name}', 42704)
		}
		refs.remotes.delete(name)
	}
	atomic_write_bytes(repository_references_path(database.root_dir), json2.encode(refs).bytes())!
}

pub fn (mut database PersistentDatabase) repository_commit(cid string) !Commit {
	return database.engine.commit_by_cid(cid) or {
		return error_with_code('unknown commit: ${cid}', 42704)
	}
}

pub fn (mut database PersistentDatabase) amend_branch_message(expected Branch, message string) ! {
	database.engine.repository.repo.require_branch_head(expected)!
	old := database.repository_commit(expected.commit_cid)!
	meta := CommitMeta{ ...old.meta, message: message }
	snapshot := Snapshot.new_with_virtual_roots(database.repository_commit_tree(old)!, old.parent_cids, meta, old.virtual_roots)
	snapshot.persist_to_persistent(mut database.engine.repository.node_store, mut
		database.engine.repository.commit_store)!
	database.engine.repository.publish_branch_head(expected.name, expected.commit_cid,
		snapshot.commit.cid, none)!
}

// replay_branch_commit publishes a single-parent commit containing a change or its inverse.
pub fn (mut database PersistentDatabase) replay_branch_commit(expected Branch, cid string, revert bool, meta CommitMeta) ! {
	database.engine.repository.repo.require_branch_head(expected)!
	current := if expected.commit_cid == '' {
		Commit{}
	} else {
		database.repository_commit(expected.commit_cid)!
	}
	change := database.repository_commit(cid)!
	if change.parent_cids.len > 1 {
		return error_with_code('a merge commit requires a mainline parent', 55000)
	}
	parent := if change.parent_cids.len == 1 {
		database.repository_commit(change.parent_cids[0])!
	} else {
		Commit{}
	}
	base := if revert { change } else { parent }
	source := if revert { parent } else { change }
	cfg := ChunkConfig.default()
	base_tree := database.repository_commit_tree(base)!
	source_tree := database.repository_commit_tree(source)!
	current_tree := database.repository_commit_tree(current)!
	merged := replay_repository_tree(base_tree, current_tree, source_tree, cfg)!
	mut set := database.begin_working_set(expected.name)!
	tree := database.rebuild_persistent_indexes(merged, set.specs, [], cfg)!
	set.replace_working_tree(tree)!
	database.commit_database_working_set(mut set, meta, CatalogPublication{
		expected: database.catalog_revision
	}, false, [])!
}

fn (mut database PersistentDatabase) repository_commit_tree(commit Commit) !Tree {
	if commit.root_cid == '' {
		return Tree{}
	}
	return Tree.load(commit.root_cid, mut database.engine.repository.node_store)
}

fn replay_repository_tree(base Tree, current Tree, source Tree, cfg ChunkConfig) !Tree {
	result := merge_item_slices(base.items()!, current.items()!, source.items()!)!
	if result.conflicts.len > 0 {
		return error_with_code('commit replay has ${result.conflicts.len} conflicting keys', 23000)
	}
	return if result.items.len == 0 { Tree{} } else { Tree.build(result.items, cfg)! }
}

// rebase_linear_branch replays a linear sequence of commits and publishes only the final head.
pub fn (mut database PersistentDatabase) rebase_linear_branch(branch Branch, onto Branch) ! {
	if branch.name == onto.name {
		return error_with_code('a rebase requires distinct branches', 22023)
	}
	database.engine.repository.repo.require_branch_head(branch)!
	database.engine.repository.repo.require_branch_head(onto)!
	base := database.engine.repository.repo.merge_base_commit(branch.commit_cid, onto.commit_cid,
		mut database.engine.repository.commit_store)!
	if base.cid == onto.commit_cid {
		return
	}
	mut commits := []Commit{}
	mut cursor := database.repository_commit(branch.commit_cid)!
	for cursor.cid != base.cid {
		if cursor.parent_cids.len != 1 {
			return error_with_code('rebase requires a linear sequence of commits', 55000)
		}
		commits << cursor
		cursor = database.repository_commit(cursor.parent_cids[0])!
	}
	cfg := ChunkConfig.default()
	specs := database.registered_specs()
	mut parent := base
	mut head := database.repository_commit(onto.commit_cid)!
	mut tree := database.repository_commit_tree(head)!
	mut snapshots := []Snapshot{cap: commits.len}
	for change in commits.reverse() {
		base_tree := database.repository_commit_tree(parent)!
		change_tree := database.repository_commit_tree(change)!
		merged := replay_repository_tree(base_tree, tree, change_tree, cfg) or {
			return error_with_code('rebase of ${change.cid}: ${err.msg()}', err.code())
		}
		tree = database.rebuild_persistent_indexes(merged, specs, [], cfg)!
		snapshot := Snapshot.new_with_virtual_roots(tree, [head.cid], change.meta, [])
		snapshots << snapshot
		head = snapshot.commit
		parent = change
	}
	for snapshot in snapshots {
		snapshot.persist_to_persistent(mut database.engine.repository.node_store, mut
			database.engine.repository.commit_store)!
	}
	database.engine.repository.publish_branch_head_checked(branch.name, branch.commit_cid, head.cid,
		CatalogPublication{ expected: database.catalog_revision }, onto)!
}

pub fn (database PersistentDatabase) repository_catalog_snapshot() []u8 {
	return database.catalog_revision.clone()
}

pub fn (mut database PersistentDatabase) import_repository_catalog(branch string, incoming []u8) ! {
	publication := catalog_for_repository_import(database.catalog_revision, incoming)!
	head := database.branch(branch)!
	database.engine.repository.publish_branch_head(head.name, head.commit_cid, head.commit_cid,
		publication)!
}

fn catalog_for_repository_import(existing []u8, incoming []u8) !CatalogPublication {
	if existing == incoming {
		return CatalogPublication{ expected: existing }
	}
	_, _, _, source := catalog_from_data(incoming)!
	if source.sql_sequences.len > 0 {
		return error_with_code('catalog transfer requires separate sequence state migration', 55000)
	}
	tables, projectors, capabilities, target := catalog_from_data(existing)!
	if tables.len + projectors.len + capabilities.len + target.sql_schemas.len + target.sql_sequences.len +
		target.sql_views.len + target.sql_table_constraints.len + target.retired_table_names.len > 0 {
		return error_with_code('the destination catalog differs from the source catalog', 55000)
	}
	return CatalogPublication{ expected: existing, updated: incoming }
}

fn sync_repository_catalog(repo PersistentRepository, expected Branch) ![]u8 {
	root := repository_root_dir_from_metadata_path(repo.path)
	mut guard := acquire_repository_io(root)!
	defer {
		release_repository_io(mut guard)
	}
	current, catalog := load_repository_publication(repo.path, repo.repo.default_branch, true)!
	if repo.repo.has_branch(expected.name) {
		current.require_branch_head(expected)!
	} else if current.has_branch(expected.name) {
		return error_with_code('branch appeared while preparing sync: ${expected.name}', 40001)
	}
	return catalog
}
