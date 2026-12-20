module storage

import os

pub struct RepositoryMetrics {
pub:
	branches    int
	commits     int
	local_bytes i64
}

pub fn repository_metrics(root string) !RepositoryMetrics {
	mut db := PersistentDatabase.open_published(root, 'main')!
	defer { db.close_without_checkpoint() }
	mut commits := s3_cid_inventory(repository_commits_path(root), .commit)!
	for cid, _ in db.engine.repository.commit_store.pending { commits[cid] = '' }
	mut size := i64(0)
	dir := repository_layout_dir(root)
	for name in os.ls(dir)! {
		path := os.join_path(dir, name)
		if os.is_file(path) && !os.is_link(path) { size += i64(os.file_size(path)) }
	}
	_, objects := blob_usage(os.join_path(dir, blob_dir))!
	return RepositoryMetrics{db.branch_names().len, commits.len, size + objects}
}

// Snapshot published repository metadata under the writer lock. Materialize
// all referenced objects (including history and remote manifests) afterwards.
// Never copy sessions, uploads, caches, access grants or job state.
pub fn snapshot_repository(source string, destination string) ! {
	src := repository_layout_dir(source)
	dst := repository_layout_dir(destination)
	if os.is_link(source) || os.is_link(src) || os.is_link(os.join_path(src, blob_dir)) || os.exists(dst) {
		return error('invalid snapshot directory')
	}
	os.mkdir_all(os.join_path(dst, blob_dir), mode: 0o700)!
	with_backup_sources([source], [], fn [src, dst] () ! {
		for name in ['repo.meta', 'catalog.meta', 'commits.chunk', 'nodes.chunk', 'checkpoint.journal',
			'branch_heads.journal'] {
			path := os.join_path(src, name)
			if os.is_link(path) { return error('linked source file') }
			if os.is_file(path) { os.cp(path, os.join_path(dst, name))! }
		}
	})!
	mut live := map[string]bool{}
	backend := blob_s3(source) or { BlobS3{} }
	mark_snapshot_blobs(destination, source, backend, mut live)!
	for digest, _ in live {
		if !valid_s3_digest(digest) || os.is_link(blob_path(source, digest)) {
			return error('invalid block')
		}
		data := read_blob_block(source, digest, -1)!
		os.write_file_array(blob_path(destination, digest), data)!
	}
}
