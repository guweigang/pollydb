module storage

import crypto.sha256
import json2
import os
import rand

const s3_cid_index_version = 2
const s3_seed_part_size = blob_block_size
const s3_seed_files = ['repo.meta', 'nodes.chunk', 'commits.chunk', 'branch_heads.journal',
	'checkpoint.journal', 'catalog.meta', 'refs.json']
const s3_seed_directories = ['markdown/chunks', 'markdown/docs', 'markdown/manifests',
	'markdown/sources', 'markdown/occurrences', 'sequence-counters', blob_dir]

struct S3SeedFile {
	path  string
	size  u64
	parts []string
}

struct S3CacheHint {
	version u64
	digest  string
}

struct S3SeedIndex {
	format_version int
	files          []S3SeedFile
	nodes          map[string]string
	commits        map[string]string
}

// import_s3_repository publishes a consistent seed of an existing local repository.
// The source uses the usual repository lock only while staging files locally.
pub fn import_s3_repository(mut store S3PublicationStore, name string, source string) !string {
	s3_database_binding_key(name)!
	if !os.is_file(repository_metadata_path(source)) {
		return error('no PollyTree repository at ${source}')
	}
	staged := os.join_path(os.temp_dir(), 'polly-s3-import-${rand.uuid_v4()}')
	os.mkdir(staged, mode: 0o700)!
	defer { os.rmdir_all(staged) or {} }
	with_backup_sources([source], [], fn [source, staged] () ! {
		stage_s3_seed(source, staged)!
	})!
	// Replay only the staged copy so published chunk files include recent SQL writes.
	replay_checkpoint_journal(staged)!
	repository := load_repository_heads(repository_metadata_path(staged), 'main')!
	index := index_s3_seed(staged, s3_cid_index_version)!
	index_data := json2.encode(index).bytes()
	index_digest := sha256.sum(index_data).hex()
	repository_id := sha256.hexhash('${name}\x00${index_digest}')
	publisher := S3RepositoryPublisher.new(repository_id)!
	binding := lookup_s3_database(mut store, name) or {
		if err.code() != 404 {
			return err
		}
		S3DatabaseBinding{}
	}
	if binding.repository_id != '' {
		if binding.repository_id != repository_id {
			// Existing imports used the v1 index encoding to derive their repository ID.
			legacy_digest := legacy_s3_seed_digest(staged)!
			if binding.repository_id != sha256.hexhash('${name}\x00${legacy_digest}') {
				return error_with_code('S3 database ${name} already points to a different snapshot',
					409)
			}
		}
		return binding.repository_id
	}
	catalog, _ := upload_s3_seed(mut store, publisher, staged, index, index_data, map[string]bool{}, S3SeedIndex{})!
	existing := publisher.read_snapshot(mut store, none) or {
		if err.code() != 404 {
			return err
		}
		S3RepositorySnapshot{}
	}
	if existing.etag != '' {
		if existing.manifest.object_index != index_digest {
			return error('S3 repository already exists with a different seed')
		}
	} else {
		mut heads := repository.branches.clone()
		if repository.default_branch !in heads {
			heads[repository.default_branch] = ''
		}
		publisher.publish(mut store, none, S3RepositoryUpdate{
			default_branch: repository.default_branch
			branches:       heads
			catalog:        catalog
			object_index:   index_digest
		}) or {
			if err.code() != 40001 {
				return err
			}
			winner := publisher.read_snapshot(mut store, none)!
			if winner.manifest.object_index != index_digest {
				return err
			}
		}
	}
	publisher.bind_database(mut store, name)!
	return repository_id
}

fn stage_s3_seed(source string, target string) ! {
	for relative in s3_seed_paths(source)! {
		from := os.join_path(repository_layout_dir(source), relative)
		to := os.join_path(repository_layout_dir(target), relative)
		mkdir_storage_path(os.dir(to))!
		os.cp(from, to)!
	}
}

fn s3_seed_paths(root string) ![]string {
	layout := repository_layout_dir(root)
	if os.is_link(layout) {
		return error('repository storage is a symbolic link: ${layout}')
	}
	mut paths := []string{}
	for name in s3_seed_files {
		path := os.join_path(layout, name)
		if os.is_link(path) || (os.exists(path) && !os.is_file(path)) {
			return error('invalid repository file ${path}')
		}
		if os.is_file(path) {
			paths << name
		}
	}
	for directory in s3_seed_directories {
		path := os.join_path(layout, directory)
		if os.is_link(path) || os.is_link(os.dir(path)) {
			return error('invalid repository directory ${path}')
		}
		if !os.is_dir(path) {
			continue
		}
		for name in os.ls(path)!.sorted() {
			if name.starts_with('.pt-') {
				continue
			}
			relative := '${directory}/${name}'
			file := os.join_path(path, name)
			if !valid_s3_seed_path(relative) || os.is_link(file) || !os.is_file(file) {
				return error('invalid repository file ${file}')
			}
			paths << relative
		}
	}
	return paths
}

fn valid_s3_seed_path(relative string) bool {
	if relative in s3_seed_files {
		return true
	}
	segments := relative.split('/')
	name := segments.last()
	return segments.len > 1 && segments[..segments.len - 1].join('/') in s3_seed_directories
		&& name != '' && !name.starts_with('.') && name.bytes().all(it.is_alnum() || it in [
		`-`,
		`_`,
		`.`,
	])
}

fn visit_s3_seed_parts(root string, relative string, visit fn ([]u8) !string) ![]string {
	path := os.join_path(repository_layout_dir(root), relative)
	mut file := os.open(path)!
	defer { file.close() }
	size := os.file_size(path)
	mut parts := []string{}
	for offset := u64(0); offset < size; offset += s3_seed_part_size {
		length := int(if size - offset < s3_seed_part_size {
			size - offset
		} else {
			u64(s3_seed_part_size)
		})
		data := file.read_bytes_at(length, offset)
		if data.len != length {
			return error('short read of repository file ${relative}')
		}
		parts << visit(data)!
	}
	return parts
}

fn index_s3_seed(root string, version int) !S3SeedIndex {
	mut files := []S3SeedFile{}
	for relative in s3_seed_paths(root)! {
		if version == s3_cid_index_version && relative in ['nodes.chunk', 'commits.chunk'] {
			continue
		}
		files << S3SeedFile{
			path:  relative
			size:  os.file_size(os.join_path(repository_layout_dir(root), relative))
			parts: visit_s3_seed_parts(root, relative, fn (data []u8) !string {
				return sha256.sum(data).hex()
			})!
		}
	}
	return S3SeedIndex{
		format_version: version
		files:          files
		nodes:          if version == s3_cid_index_version {
			s3_cid_inventory(repository_nodes_path(root), .node)!
		} else {
			map[string]string{}
		}
		commits:        if version == s3_cid_index_version {
			s3_cid_inventory(repository_commits_path(root), .commit)!
		} else {
			map[string]string{}
		}
	}
}

// Keep the original field order and encoding for idempotent imports into v1 repositories.
struct S3LegacySeedIndex {
	format_version int
	files          []S3SeedFile
}

fn legacy_s3_seed_digest(root string) !string {
	index := index_s3_seed(root, 1)!
	return sha256.hexhash(json2.encode(S3LegacySeedIndex{ format_version: 1, files: index.files }))
}

// restore_s3_repository builds a snapshot in a private staging directory and
// publishes the local cache directory only after every referenced part verifies.
pub fn restore_s3_repository(mut store S3PublicationStore, name string, cache string) !string {
	binding := lookup_s3_database(mut store, name)!
	publisher := S3RepositoryPublisher.new(binding.repository_id)!
	snapshot := publisher.read_snapshot(mut store, none)!
	return restore_s3_snapshot(mut store, publisher, snapshot, cache)
}

fn restore_s3_snapshot(mut store S3PublicationStore, publisher S3RepositoryPublisher, snapshot S3RepositorySnapshot, cache string) !string {
	index_data := publisher.read_object(mut store, snapshot.manifest.object_index)!
	mut index := json2.decode[S3SeedIndex](index_data.bytestr())!
	validate_s3_seed_index(index)!
	if snapshot.manifest.sequences.len > 0 {
		mut files := []S3SeedFile{}
		mut replaced := map[string]bool{}
		for id, digest in snapshot.manifest.sequences {
			path := 'sequence-counters/${id}'
			if !valid_s3_seed_path(path) || !valid_s3_digest(digest) {
				return error('invalid S3 sequence counter reference')
			}
			files << S3SeedFile{ path: path, size: 16, parts: [digest] }
			replaced[path] = true
		}
		files << index.files.filter(it.path !in replaced)
		index = S3SeedIndex{ ...index, files: files }
		validate_s3_seed_index(index)!
	}
	parent := os.join_path(s3_cache_path(cache)!, publisher.repository_id)
	mkdir_storage_path(parent, mode: 0o700)!
	root := os.join_path(parent, snapshot.digest)
	if os.exists(root) {
		verify_s3_seed_repository(root, snapshot, index)!
		remember_s3_cache_root(parent, snapshot) or {}
		return root
	}
	previous := previous_s3_cache_root(parent, snapshot.manifest.parent)!
	staged := os.join_path(parent, '.restore-${rand.uuid_v4()}')
	mkdir_s3_staging(staged)!
	defer { os.rmdir_all(staged) or {} }
	for file in index.files {
		if previous != '' && file.path !in ['nodes.chunk', 'commits.chunk']
			&& matches_s3_seed_file(previous, file) {
			path := os.join_path(repository_layout_dir(staged), file.path)
			mkdir_storage_path(os.dir(path))!
			os.cp(os.join_path(repository_layout_dir(previous), file.path), path)!
		} else {
			write_s3_seed_file(mut store, publisher, staged, file)!
		}
	}
	if index.format_version == s3_cid_index_version {
		restore_s3_cids(mut store, publisher, staged, previous, index)!
	}
	verify_s3_seed_repository(staged, snapshot, index)!
	os.rename_dir(staged, root) or {
		if !os.is_dir(root) {
			return err
		}
		verify_s3_seed_repository(root, snapshot, index)!
	}
	remember_s3_cache_root(parent, snapshot) or {}
	return root
}

fn read_s3_cache_hint(parent string) S3CacheHint {
	data := os.read_file(os.join_path(parent, 'last-restored')) or { return S3CacheHint{} }
	return json2.decode[S3CacheHint](data) or { S3CacheHint{} }
}

fn previous_s3_cache_root(parent string, parent_digest string) !string {
	for digest in [read_s3_cache_hint(parent).digest, parent_digest] {
		if valid_s3_digest(digest) {
			path := os.join_path(parent, digest)
			if os.is_dir(path) && !os.is_link(path) {
				return path
			}
		}
	}
	// Daemons that only wrote v1 caches did not leave a hint.
	mut newest := ''
	mut newest_mtime := i64(0)
	for name in os.ls(parent)! {
		if !valid_s3_digest(name) {
			continue
		}
		path := os.join_path(parent, name)
		if !os.is_dir(path) || os.is_link(path) {
			continue
		}
		modified := os.file_last_mod_unix(path)
		if newest == '' || modified > newest_mtime {
			newest = path
			newest_mtime = modified
		}
	}
	return newest
}

fn remember_s3_cache_root(parent string, snapshot S3RepositorySnapshot) ! {
	if read_s3_cache_hint(parent).digest == snapshot.digest {
		return
	}
	// Concurrent restores can finish in a different order than their publications.
	mut guard := acquire_repository_lock(os.join_path(parent, 'cache.lock'))!
	defer { guard.release() }
	if snapshot.manifest.version >= read_s3_cache_hint(parent).version {
		hint := S3CacheHint{ version: snapshot.manifest.version, digest: snapshot.digest }
		atomic_write_bytes(os.join_path(parent, 'last-restored'), json2.encode(hint).bytes())!
	}
}

fn upload_s3_seed(mut store S3PublicationStore, publisher S3RepositoryPublisher, root string, index S3SeedIndex, index_data []u8, known map[string]bool, base S3SeedIndex) !(string, string) {
	for file in index.files {
		if file.parts.all(it in known) {
			continue
		}
		actual := visit_s3_seed_parts(root, file.path, fn [publisher, mut store, known] (part []u8) !string {
			digest := sha256.sum(part).hex()
			if digest in known {
				return digest
			}
			return publisher.upload_object(mut store, part)
		})!
		if actual != file.parts {
			return error('S3 publication file changed during upload: ${file.path}')
		}
	}
	upload_s3_cids(mut store, publisher, root, index, base)!
	catalog := read_catalog_snapshot(root)!
	catalog_digest := sha256.sum(catalog).hex()
	if catalog_digest !in known {
		publisher.upload_object(mut store, catalog)!
	}
	index_digest := publisher.upload_object(mut store, index_data)!
	return catalog_digest, index_digest
}

fn validate_s3_seed_index(index S3SeedIndex) ! {
	if index.format_version !in [1, s3_cid_index_version] {
		return error('unsupported PollyTree S3 seed index format')
	}
	if index.format_version == s3_cid_index_version {
		validate_s3_cid_inventory(index.nodes, .node)!
		validate_s3_cid_inventory(index.commits, .commit)!
	}
	mut seen := map[string]bool{}
	for file in index.files {
		if index.format_version == s3_cid_index_version && file.path in ['nodes.chunk', 'commits.chunk'] {
			return error('S3 CID index contains a physical chunk file')
		}
		if !valid_s3_seed_path(file.path) || file.path.to_lower() in seen {
			return error('invalid or duplicate S3 seed path ${file.path}')
		}
		seen[file.path.to_lower()] = true
		if u64(file.parts.len) != file.size / s3_seed_part_size + u64(file.size % s3_seed_part_size != 0)
			|| !file.parts.all(valid_s3_digest(it)) {
			return error('invalid S3 seed parts for ${file.path}')
		}
	}
	if 'repo.meta' !in seen {
		return error('S3 seed has no repository metadata')
	}
}

fn write_s3_seed_file(mut store S3PublicationStore, publisher S3RepositoryPublisher, root string, file S3SeedFile) ! {
	path := os.join_path(repository_layout_dir(root), file.path)
	mkdir_storage_path(os.dir(path))!
	mut output := os.create(path)!
	defer { output.close() }
	mut remaining := file.size
	for digest in file.parts {
		data := publisher.read_object(mut store, digest)!
		expected := if remaining < s3_seed_part_size { remaining } else { u64(s3_seed_part_size) }
		if u64(data.len) != expected || output.write(data)! != data.len {
			return error('incorrect S3 seed part length for ${file.path}')
		}
		remaining -= expected
	}
}

fn verify_s3_seed_repository(root string, snapshot S3RepositorySnapshot, index S3SeedIndex) ! {
	for file in index.files {
		if !matches_s3_seed_file(root, file) {
			return error('S3 cache checksum mismatch for ${file.path}')
		}
	}
	if index.format_version == s3_cid_index_version {
		if s3_cid_inventory(repository_nodes_path(root), .node)! != index.nodes
			|| s3_cid_inventory(repository_commits_path(root), .commit)! != index.commits {
			return error('S3 cache CID inventory does not match its index')
		}
		for _, cid in snapshot.manifest.branches {
			if cid != '' && cid !in index.commits {
				return error('S3 CID index is missing branch head ${cid}')
			}
		}
	}
	repo := Repository.open_published(repository_metadata_path(root))!
	mut heads := repo.branches.clone()
	if repo.default_branch !in heads {
		heads[repo.default_branch] = ''
	}
	if repo.default_branch != snapshot.manifest.default_branch || heads != snapshot.manifest.branches {
		return error('S3 seed branch heads do not match its manifest')
	}
	if sha256.sum(read_catalog_snapshot(root)!).hex() != snapshot.manifest.catalog {
		return error('S3 seed catalog does not match its manifest')
	}
}

fn matches_s3_seed_file(root string, file S3SeedFile) bool {
	path := os.join_path(repository_layout_dir(root), file.path)
	if !os.is_file(path) || os.is_link(path) || os.file_size(path) != file.size {
		return false
	}
	parts := visit_s3_seed_parts(root, file.path, fn (data []u8) !string {
		return sha256.sum(data).hex()
	}) or { return false }
	return parts == file.parts
}

// Initialize the repository for a Meta-managed bucket. Meta publishes the name
// after this succeeds, so the legacy import binding is unnecessary.
pub fn initialize_s3_managed_bucket(mut store S3PublicationStore, root string) !string {
	id := 's3-bucket-' + rand.uuid_v4()
	publisher := S3RepositoryPublisher.new(id)!
	replay_checkpoint_journal(root)!
	repo := load_repository_heads(repository_metadata_path(root), 'main')!
	index := index_s3_seed(root, s3_cid_index_version)!
	catalog, index_digest := upload_s3_seed(mut store, publisher, root, index,
		json2.encode(index).bytes(), map[string]bool{}, S3SeedIndex{})!
	mut branches := repo.branches.clone()
	if repo.default_branch !in branches {
		branches[repo.default_branch] = ''
	}
	publisher.publish(mut store, none, S3RepositoryUpdate{
		default_branch: repo.default_branch
		branches: branches
		catalog: catalog
		object_index: index_digest
	})!
	return id
}
