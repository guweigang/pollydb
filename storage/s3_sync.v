module storage

import crypto.sha256
import json2

pub struct S3BranchSyncOptions {
pub:
	source_database     string
	target_database     string
	source_branch       string
	target_branch       string
	allow_create_target bool
}

pub struct S3BranchSyncResult {
pub:
	status         string
	source_commit  string
	target_before  string
	target_after   string
	nodes_copied   int
	commits_copied int
}

struct S3SyncSide {
	publisher S3RepositoryPublisher
mut:
	store S3PublicationStore
}

struct S3SyncView {
	snapshot S3RepositorySnapshot
	index    S3SeedIndex
	catalog  []u8
}

struct S3SyncPlan {
mut:
	commits        map[string]Commit
	nodes          map[string]bool
	markdown_ids   map[string]bool
	object_blobs   map[string]bool
	staged         map[string]bool
	nodes_copied   int
	commits_copied int
}

fn open_s3_sync_side(mut store S3PublicationStore, database string) !S3SyncSide {
	binding := lookup_s3_database(mut store, database)!
	return S3SyncSide{
		publisher: S3RepositoryPublisher.new(binding.repository_id)!
		store:     store
	}
}

fn (mut side S3SyncSide) read_sync_view(previous ?S3RepositorySnapshot) !S3SyncView {
	snapshot := side.publisher.read_snapshot(mut side.store, previous)!
	index := read_s3_seed_index(mut side.store, side.publisher, snapshot)!
	if index.format_version != s3_cid_index_version {
		return error('S3 branch sync requires a V2 CID index')
	}
	catalog := side.publisher.read_object(mut side.store, snapshot.manifest.catalog)!
	_, _, _, metadata := catalog_from_data(catalog)!
	if metadata.sql_sequences.len > 0 {
		return error_with_code('S3 branch sync requires separate SQL sequence state migration', 55000)
	}
	return S3SyncView{ snapshot: snapshot, index: index, catalog: catalog }
}

pub fn sync_s3_branch(mut source_store S3PublicationStore, mut target_store S3PublicationStore, options S3BranchSyncOptions) !S3BranchSyncResult {
	if !valid_branch_name(options.source_branch) || !valid_branch_name(options.target_branch) {
		return error('invalid S3 sync source or target branch')
	}
	mut source := open_s3_sync_side(mut source_store, options.source_database)!
	mut target := open_s3_sync_side(mut target_store, options.target_database)!
	from := source.read_sync_view(none)!
	source_head := from.snapshot.manifest.branches[options.source_branch] or {
		return error('source branch does not exist: ${options.source_branch}')
	}
	mut plan := S3SyncPlan{}
	mut planned := false
	mut previous := ?S3RepositorySnapshot(none)
	mut target_existed := false
	mut initial_head := ''
	for attempt in 0 .. s3_publication_attempts {
		into := target.read_sync_view(previous)!
		previous = into.snapshot
		exists := options.target_branch in into.snapshot.manifest.branches
		target_head := into.snapshot.manifest.branches[options.target_branch]
		if attempt == 0 {
			initial_head = target_head
		}
		if !exists && (target_existed || !options.allow_create_target) {
			return error_with_code('target branch is missing: ${options.target_branch}', 40001)
		}
		target_existed = exists
		if exists && target_head == source_head {
			return plan.result('up_to_date', source_head, initial_head, target_head)
		}
		if !planned {
			plan.commits = plan.read_s3_sync_history(mut source, mut target, from.index.commits,
				into.index.commits, source_head)!
		}
		if target_head != '' && target_head !in plan.commits {
			if target.s3_sync_contains(into.index.commits, target_head, source_head)! {
				return plan.result('target_ahead', source_head, initial_head, target_head)
			}
			return error_with_code('target branch has diverged (source ${source_head}, target ${target_head})', 40001)
		}
		catalog := s3_sync_catalog_for_import(into.catalog, from.catalog)!
		if !planned {
			plan.walk_s3_sync_nodes(mut source, mut target, from.index.nodes, into.index.nodes)!
			planned = true
		}
		update := plan.prepare_s3_sync_update(mut source, mut target, from, into, options.target_branch,
			source_head, catalog)!
		target.publisher.publish(mut target.store, into.snapshot, update) or {
			if err.code() != 40001 {
				return err
			}
			s3_sequence_conflict_delay(attempt)
			continue
		}
		return plan.result('applied', source_head, initial_head, source_head)
	}
	return error_with_code('S3 target changed too often during branch sync', 40001)
}

fn (plan S3SyncPlan) result(status string, source string, before string, after string) S3BranchSyncResult {
	return S3BranchSyncResult{
		status:         status
		source_commit:  source
		target_before:  before
		target_after:   after
		nodes_copied:   plan.nodes_copied
		commits_copied: plan.commits_copied
	}
}

fn s3_sync_has_object(cid string, digest string, target map[string]string) !bool {
	if existing := target[cid] {
		if existing != digest {
			return error('S3 repositories disagree on object digest for CID ${cid}')
		}
		return true
	}
	return false
}

fn read_s3_sync_object(mut source S3SyncSide, mut target S3SyncSide, digest string, indexed bool) !([]u8, bool) {
	data, found := target.publisher.find_object(mut target.store, digest)!
	if found {
		return data, true
	}
	if indexed {
		return error('target S3 index references missing object ${digest}')
	}
	return source.publisher.read_object(mut source.store, digest)!, false
}

fn (mut plan S3SyncPlan) read_s3_sync_history(mut source S3SyncSide, mut target S3SyncSide, from map[string]string, into map[string]string, head string) !map[string]Commit {
	mut commits := map[string]Commit{}
	mut queue := [head]
	for queue.len > 0 {
		cid := queue.pop()
		if cid == '' || cid in commits {
			continue
		}
		digest := from[cid] or { return error('source S3 index is missing commit ${cid}') }
		indexed := s3_sync_has_object(cid, digest, into)!
		data, found := read_s3_sync_object(mut source, mut target, digest, indexed)!
		if found {
			plan.staged[digest] = true
		}
		commit := Commit.from_data(data)!
		if commit.cid != cid {
			return error('S3 commit payload does not match CID ${cid}')
		}
		commits[cid] = commit
		queue << commit.parent_cids
	}
	return commits
}

fn (mut side S3SyncSide) s3_sync_contains(inventory map[string]string, head string, ancestor string) !bool {
	if ancestor == '' {
		return true
	}
	if ancestor !in inventory {
		return false
	}
	mut seen := map[string]bool{}
	mut queue := [head]
	for queue.len > 0 {
		cid := queue.pop()
		if cid == ancestor {
			return true
		}
		if cid in seen {
			continue
		}
		seen[cid] = true
		digest := inventory[cid] or { return error('target S3 index is missing commit ${cid}') }
		data := side.publisher.read_object(mut side.store, digest)!
		commit := Commit.from_data(data)!
		if commit.cid != cid {
			return error('S3 commit payload does not match CID ${cid}')
		}
		queue << commit.parent_cids
	}
	return false
}

fn (mut plan S3SyncPlan) walk_s3_sync_nodes(mut source S3SyncSide, mut target S3SyncSide, from map[string]string, into map[string]string) ! {
	object_codec := TypedRowCodec.new(s3_endpoint_table_spec()!.table)
	object_row_prefix := database_table_row_prefix(s3_endpoint_table_name)
	mut queue := []string{}
	for _, commit in plan.commits {
		queue << commit.root_cid
		for root in commit.virtual_roots {
			// Older commits can retain stale virtual roots without their objects.
			if root.root_cid in from {
				queue << root.root_cid
			} else if root.root_cid != '' && root.fresh {
				return error('source S3 index is missing virtual root ${root.root_cid}')
			}
		}
	}
	for queue.len > 0 {
		cid := queue.pop()
		if cid == '' || cid in plan.nodes {
			continue
		}
		digest := from[cid] or { return error('source S3 index is missing node ${cid}') }
		indexed := s3_sync_has_object(cid, digest, into)!
		data, found := read_s3_sync_object(mut source, mut target, digest, indexed)!
		if cid_for_bytes(data) != cid {
			return error('S3 node payload does not match CID ${cid}')
		}
		layout := NodeLayout.from_bytes(data)!
		if layout.kind == .internal {
			for i in 0 .. layout.item_count {
				queue << layout.child_cid_view(i)!.bytestr()
			}
		} else {
			for i in 0 .. layout.item_count {
				if has_prefix_bytes(layout.key_view(i), object_row_prefix) {
					blob := s3_endpoint_sync_blob(object_codec, layout.value_view(i))!
					plan.object_blobs[blob] = true
				}
				markdown, blobs := s3_sync_row_refs(layout.value_view(i))
				for blob_ref in blobs {
					plan.object_blobs[blob_ref] = true
				}
				for id in markdown {
					plan.markdown_ids[id] = true
				}
			}
		}
		if !found {
			target.publisher.upload_object(mut target.store, data)!
			plan.nodes_copied++
		}
		plan.staged[digest] = true
		plan.nodes[cid] = true
	}
}

fn (mut plan S3SyncPlan) prepare_s3_sync_update(mut source S3SyncSide, mut target S3SyncSide, from S3SyncView, into S3SyncView, branch string, head string, catalog CatalogPublication) !S3RepositoryUpdate {
	mut nodes := into.index.nodes.clone()
	mut commits := into.index.commits.clone()
	for cid, commit in plan.commits {
		digest := from.index.commits[cid]
		known := s3_sync_has_object(cid, digest, commits)!
		if !known && digest !in plan.staged {
			data := commit.data()
			if sha256.sum(data).hex() != digest {
				return error('source commit encoding does not match S3 index for CID ${cid}')
			}
			target.publisher.upload_object(mut target.store, data)!
			plan.staged[digest] = true
			plan.commits_copied++
		}
		commits[cid] = digest
	}
	for cid in plan.nodes.keys() {
		digest := from.index.nodes[cid]
		known := s3_sync_has_object(cid, digest, nodes)!
		if !known && digest !in plan.staged {
			data := source.publisher.read_object(mut source.store, digest)!
			_ = s3_sync_payload(.node, cid, data)!
			target.publisher.upload_object(mut target.store, data)!
			plan.staged[digest] = true
			plan.nodes_copied++
		}
		nodes[cid] = digest
	}
	mut files := into.index.files.filter(it.path !in ['repo.meta', 'branch_heads.journal',
		'checkpoint.journal'])
	plan.copy_s3_sync_markdown(mut source, mut target, from.index.files, mut files)!
	plan.copy_s3_endpoint_blobs(mut source, mut target, from.index.files, mut files)!
	mut catalog_digest := into.snapshot.manifest.catalog
	if catalog.updated.len > 0 {
		files = files.filter(it.path != 'catalog.meta')
		files << target.upload_s3_sync_file('catalog.meta', catalog.updated)!
		catalog_digest = target.publisher.upload_object(mut target.store, catalog.updated)!
	}
	mut branches := into.snapshot.manifest.branches.clone()
	branches[branch] = head
	repo := Repository{
		default_branch: into.snapshot.manifest.default_branch
		branches:       branches
	}
	files << target.upload_s3_sync_file('repo.meta', repo.data())!
	index := S3SeedIndex{ format_version: s3_cid_index_version, files: files, nodes: nodes, commits: commits }
	validate_s3_seed_index(index)!
	index_digest := target.publisher.upload_object(mut target.store, json2.encode(index).bytes())!
	return S3RepositoryUpdate{
		default_branch: repo.default_branch
		branches:       branches
		catalog:        catalog_digest
		object_index:   index_digest
		sequences:      into.snapshot.manifest.sequences
	}
}

fn (mut side S3SyncSide) upload_s3_sync_file(path string, data []u8) !S3SeedFile {
	mut parts := []string{}
	for offset := 0; offset < data.len; offset += s3_seed_part_size {
		length := if data.len - offset < s3_seed_part_size {
			data.len - offset
		} else {
			s3_seed_part_size
		}
		parts << side.publisher.upload_object(mut side.store, data[offset..offset + length])!
	}
	return S3SeedFile{ path: path, size: u64(data.len), parts: parts }
}

// Read only the binding and publication objects belonging to the authorized database.
pub fn read_s3_peer_object(mut store S3PublicationStore, database string, key string) !S3ObjectRead {
	if key == s3_database_binding_key(database)! {
		return store.get(key, '')
	}
	binding := lookup_s3_database(mut store, database)!
	publisher := S3RepositoryPublisher.new(binding.repository_id)!
	root := publisher.root + '/'
	if !key.starts_with(root) {
		return error_with_code('object is outside the Polly-Link repository', 403)
	}
	path := key[root.len..]
	if path == 'HEAD' || (path.starts_with('objects/') && valid_s3_digest(path.all_after('/')))
		|| (path.starts_with('manifests/') && path.ends_with('.json')
			&& valid_s3_digest(path.all_after('/').all_before_last('.json'))) {
		return store.get(key, '')
	}
	return error_with_code('invalid Polly-Link object key', 400)
}
