module storage

import crypto.sha256
import os
import time

struct LocalBlob {
	path   string
	digest string
}

// Physical inventory includes historical blocks and manifests. A successful
// conditional PUT alone is not sufficient authorization to remove a local copy.
pub fn migrate_blobs(roots []string, store AwsS3Store, apply bool, prune bool) ! {
	backend := BlobS3{ store: store }
	mut files := []LocalBlob{}
	mut verified := map[string]bool{}
	mut bytes := i64(0)
	for root in roots {
		dir := os.join_path(repository_layout_dir(root), blob_dir)
		if os.is_link(dir) { return error('refusing linked blob directory') }
		if !os.exists(dir) { continue }
		for name in os.ls(dir)! {
			if !valid_s3_digest(name) { continue }
			path := os.join_path(dir, name)
			if os.is_link(path) || !os.is_file(path) { return error('invalid local blob: ' + path) }
			data := os.read_bytes(path)!
			if sha256.sum(data).hex() != name { return error('corrupt local blob: ' + name) }
			files << LocalBlob{path, name}
			bytes += data.len
			if name in verified { continue }
			if apply {
				backend.ensure_remote(name, data)!
			}
			verified[name] = true
		}
	}
	if apply && prune {
		for file in files {
			if os.is_link(file.path) || sha256.sum(os.read_bytes(file.path)!).hex() != file.digest {
				return error('local blob changed: ' + file.path)
			}
			os.rm(file.path)!
		}
	}
	println('blob-migrate apply=${apply} files=${files.len} unique=${verified.len} bytes=${bytes} prune_local=${prune}')
}

// Commit IDs can be opened directly even when a branch has moved. Walk every
// retained commit, including the journal overlay, without checkpointing it.
fn mark_repository_blobs(root string, backend BlobS3, mut live map[string]bool) ! {
	mark_snapshot_blobs(root,root,backend,mut live)!
}

fn mark_snapshot_blobs(root string, source string, backend BlobS3, mut live map[string]bool) ! {
	mut guard := acquire_repository_io(root)!
	mut locked := true
	defer { if locked { guard.release() } }
	for path in [repository_commits_path(root), repository_nodes_path(root)] {
		if !os.is_file(path) { return error('missing repository chunk file: ' + path) }
	}
	mut timer := time.new_stopwatch()
	mut db := open_database_profiled_locked(LocalDatabaseBackendProvider.new(root, 'main'), .published, mut timer)!.database
	defer { db.close_without_checkpoint() }
	mut repo := &db.engine.repository
	mut commits := s3_cid_inventory(repository_commits_path(root), .commit)!
	for cid, _ in repo.commit_store.pending { commits[cid] = '' }
	for _, head in repo.repo.branches {
		if head != '' && head !in commits { return error('missing branch head ' + head) }
	}
	// The published snapshot owns its immutable nodes. Do not hold the
	// writer lock while walking history or fetching S3 manifests.
	guard.release()
	locked = false
	mut queue := []string{}
	for cid, _ in commits {
		commit := repo.commit_store.get(cid)!
		if commit.cid != cid { return error('invalid commit ' + cid) }
		for parent in commit.parent_cids {
			if parent !in commits { return error('missing parent commit ' + parent) }
		}
		queue << commit.root_cid
		for virtual in commit.virtual_roots {
			if virtual.fresh || repo.node_store.has(virtual.root_cid) { queue << virtual.root_cid }
		}
	}
	codec := TypedRowCodec.new(s3_endpoint_table_spec()!.table)
	prefix := database_table_row_prefix(s3_endpoint_table_name)
	mut seen := map[string]bool{}
	mut refs := map[string]bool{}
	for queue.len > 0 {
		cid := queue.pop()
		if cid == '' || cid in seen { continue }
		data := repo.node_store.get_bytes(cid.bytes())!
		if cid_for_bytes(data) != cid { return error('corrupt node ' + cid) }
		seen[cid] = true
		layout := NodeLayout.from_bytes(data)!
		for i in 0 .. layout.item_count {
			if layout.kind == .internal {
				queue << layout.child_cid_view(i)!.bytestr()
				continue
			}
			value := layout.value_view(i)
			if has_prefix_bytes(layout.key_view(i), prefix) {
				digest := s3_endpoint_sync_blob(codec, value)!
				refs[digest] = true
			}
			_, blobs := s3_sync_row_refs(value)
			for ref in blobs { refs[ref] = true }
		}
	}
	for ref, _ in refs {
		digest := ref.all_after(':')
		live[digest] = true
		if ref.starts_with(blob_manifest_prefix) {
			// Bypass the evictable cache. A missing manifest must stop the sweep.
			data := if os.is_file(blob_path(source, digest)) {
				if os.is_link(blob_path(source,digest)) { return error('linked manifest') }
				read_blob_block(source, digest, -1)!
			} else if backend.id == '' && source != root {
				return error('manifest absent from backup')
			} else {
				backend.fetch(digest)!
			}
			manifest := decode_blob_manifest(data)!
			for block in manifest.blocks { live[block.digest] = true }
		}
	}
	mut uploads := S3MultipartRepository.new(root, none)
	dir := os.dir(uploads.session_path('placeholder'))
	if !os.exists(dir) { return }
	if os.is_link(dir) || !os.is_dir(dir) { return error('invalid upload directory') }
	mut multipart := acquire_repository_lock(repository_lock_path(root, 'multipart.lock')!)!
	defer { multipart.release() }
	now := time.utc().unix()
	for name in os.ls(dir)! {
		if !name.ends_with('.json') { continue }
		id := name[..name.len - 5]
		if id in db.catalog_metadata.multipart_receipts { continue }
		session, _ := uploads.read_session(id)!
		if session.state in ['aborted', 'expired'] || session.has_expired(now) { continue }
		if session.state !in ['open', 'sealed', 'completing'] {
			return error('unknown multipart session state')
		}
		// Completing uploads stay pinned until a receipt or a durable expiry fence.
		for _, part in session.parts {
			for block in part.blocks { live[block.digest] = true }
		}
		for part in session.selected {
			for block in part.blocks { live[block.digest] = true }
		}
	}
}

struct BlobCandidate {
	digest string
	etag   string
	size   i64
}

// The caller fences writers on all repositories sharing the prefix. Never
// delete during pagination or before every repository and manifest was read.
pub fn collect_blobs(roots []string, store AwsS3Store, grace i64, apply bool) ! {
	candidates, retained := blob_candidates(roots, store, grace)!
	mut bytes := i64(0)
	for item in candidates {
		bytes += item.size
		println('candidate ${item.digest} bytes=${item.size}')
		if apply {
			creds := store.client.credentials
			id := sha256.hexhash([creds.endpoint, creds.bucket, store.prefix].join('\x00'))
			recorded_delete(store, blob_job_dir(roots, id), item, 'manual')!
		}
	}
	println('blob-gc apply=${apply} retained=${retained} candidates=${candidates.len} bytes=${bytes}')
}

fn delete_candidate(store AwsS3Store, item BlobCandidate) !int {
	key := blob_dir + '/' + item.digest
	response := store.request(.delete, key, [], {
		'if-match': '"' + item.etag + '"'
	})!
	return response.status_code
}

fn blob_candidates(roots []string, store AwsS3Store, grace i64) !([]BlobCandidate, int) {
	if roots.len == 0 || grace <= 0 || store.prefix == '' {
		return error('blob-gc requires repositories, a dedicated non-empty prefix and a positive grace period')
	}
	backend := BlobS3{ store: store }
	mut live := map[string]bool{}
	for root in roots { mark_repository_blobs(root, backend, mut live)! }
	cutoff := time.utc().unix() - grace
	prefix := store.object_key(blob_dir + '/')
	mut token := ''
	mut tokens := map[string]bool{}
	mut candidates := []BlobCandidate{}
	for {
		page := store.client.list(prefix: prefix, delimiter: '/', continuation_token: token)!
		for object in page.objects {
			if !object.key.starts_with(prefix) { continue }
			digest := object.key[prefix.len..]
			if !valid_s3_digest(digest) || digest in live { continue }
			if object.etag == '' || object.etag.contains_any('\r\n"') {
				return error('missing or invalid blob ETag')
			}
			modified := time.parse_iso8601(object.last_modified)!
			if modified.unix() >= cutoff { continue }
			candidates << BlobCandidate{digest, object.etag, object.size}
		}
		if !page.is_truncated { break }
		token = page.next_continuation_token
		if token == '' || token in tokens { return error('invalid S3 pagination') }
		tokens[token] = true
	}
	return candidates, live.len
}

fn (backend BlobS3) ensure_remote(digest string, data []u8) ! {
	mut remote := backend.store
	existing := remote.get(blob_dir + '/' + digest, '')!
	if existing.status == .missing {
		backend.put(digest, data)!
		backend.fetch(digest)!
	} else if existing.status != .found || sha256.sum(existing.data).hex() != digest {
		return error('invalid remote blob: ' + digest)
	}
}
