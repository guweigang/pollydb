module storage

import crypto.sha256
import json2
import os
import rand

const s3_seed_part_size = 8 * 1024 * 1024
const s3_seed_files = ['repo.meta', 'nodes.chunk', 'commits.chunk', 'branch_heads.journal',
	'checkpoint.journal', 'catalog.meta', 'refs.json']
const s3_seed_directories = ['markdown/chunks', 'markdown/docs', 'markdown/manifests',
	'markdown/sources', 'markdown/occurrences', 'sequence-counters']

struct S3SeedFile {
	path  string
	size  u64
	parts []string
}

struct S3SeedIndex {
	format_version int
	files          []S3SeedFile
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
	index := index_s3_seed(staged)!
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
			return error_with_code('S3 database ${name} already points to a different snapshot', 409)
		}
		return repository_id
	}
	catalog, _ := upload_s3_seed(mut store, publisher, staged, index, index_data, map[string]bool{})!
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
		os.mkdir_all(os.dir(to))!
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

fn index_s3_seed(root string) !S3SeedIndex {
	mut files := []S3SeedFile{}
	for relative in s3_seed_paths(root)! {
		files << S3SeedFile{
			path:  relative
			size:  os.file_size(os.join_path(repository_layout_dir(root), relative))
			parts: visit_s3_seed_parts(root, relative, fn (data []u8) !string {
				return sha256.sum(data).hex()
			})!
		}
	}
	return S3SeedIndex{ format_version: 1, files: files }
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
			files << S3SeedFile{path: path, size: 16, parts: [digest]}
			replaced[path] = true
		}
		files << index.files.filter(it.path !in replaced)
		index = S3SeedIndex{format_version: index.format_version, files: files}
		validate_s3_seed_index(index)!
	}
	parent := os.join_path(cache, publisher.repository_id)
	os.mkdir_all(parent, mode: 0o700)!
	root := os.join_path(parent, snapshot.digest)
	if os.exists(root) {
		verify_s3_seed_repository(root, snapshot, index)!
		return root
	}
	staged := os.join_path(parent, '.restore-${rand.uuid_v4()}')
	os.mkdir(staged, mode: 0o700)!
	defer { os.rmdir_all(staged) or {} }
	for file in index.files {
		write_s3_seed_file(mut store, publisher, staged, file)!
	}
	verify_s3_seed_repository(staged, snapshot, index)!
	os.rename_dir(staged, root) or {
		if !os.is_dir(root) {
			return err
		}
		verify_s3_seed_repository(root, snapshot, index)!
	}
	return root
}

fn upload_s3_seed(mut store S3PublicationStore, publisher S3RepositoryPublisher, root string, index S3SeedIndex, index_data []u8, known map[string]bool) !(string, string) {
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
	catalog := read_catalog_snapshot(root)!
	catalog_digest := sha256.sum(catalog).hex()
	if catalog_digest !in known {
		publisher.upload_object(mut store, catalog)!
	}
	index_digest := publisher.upload_object(mut store, index_data)!
	return catalog_digest, index_digest
}

fn validate_s3_seed_index(index S3SeedIndex) ! {
	if index.format_version != 1 {
		return error('unsupported PollyTree S3 seed index format')
	}
	mut seen := map[string]bool{}
	for file in index.files {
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
	os.mkdir_all(os.dir(path))!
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
		path := os.join_path(repository_layout_dir(root), file.path)
		if !os.is_file(path) || os.is_link(path) || os.file_size(path) != file.size {
			return error('missing or truncated S3 cache file ${file.path}')
		}
		parts := visit_s3_seed_parts(root, file.path, fn (data []u8) !string {
			return sha256.sum(data).hex()
		})!
		if parts != file.parts {
			return error('S3 cache checksum mismatch for ${file.path}')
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
