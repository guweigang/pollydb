module storage

import crypto.sha256
import json2
import rand

pub enum S3ReadStatus {
	found
	not_modified
	missing
}

pub enum S3WriteStatus {
	written
	condition_failed
}

pub struct S3ObjectRead {
pub:
	status S3ReadStatus
	etag   string
	data   []u8
}

// An empty if_match on put means If-None-Match: *. An empty if_none_match
// on get means an unconditional read. Transport failures propagate as errors.
pub interface S3PublicationStore {
mut:
	get(key string, if_none_match string) !S3ObjectRead
	put(key string, data []u8, if_match string) !S3WriteStatus
}

pub struct S3RepositoryPublisher {
	root          string
	repository_id string
}

pub struct S3RepositoryManifest {
pub:
	format_version int
	repository_id  string
	publication_id string
	parent         string
	version        u64
	default_branch string
	branches       map[string]string
	catalog        string
	object_index   string
	sequences      map[string]string
}

pub struct S3RepositorySnapshot {
pub:
	etag     string
	digest   string
	manifest S3RepositoryManifest
}

pub struct S3RepositoryUpdate {
pub:
	default_branch string
	branches       map[string]string
	catalog        string
	object_index   string
	sequences      map[string]string
}

pub struct S3DatabaseBinding {
pub:
	format_version int
	repository_id  string
}

struct S3RepositoryHead {
	digest string
}

pub fn S3RepositoryPublisher.new(repository_id string) !S3RepositoryPublisher {
	if repository_id.len == 0 || !repository_id.bytes().all(it.is_alnum() || it == `-` || it == `_`) {
		return error('invalid S3 repository ID')
	}
	return S3RepositoryPublisher{
		root:          'repos/${repository_id}'
		repository_id: repository_id
	}
}

fn s3_database_binding_key(name string) !string {
	if name.len == 0 || name.len > 63 || !name.bytes().all(it.is_alnum() || it == `-` || it == `_`) {
		return error('invalid S3 database name')
	}
	return 'databases/${name}.json'
}

pub fn lookup_s3_database(mut store S3PublicationStore, name string) !S3DatabaseBinding {
	key := s3_database_binding_key(name)!
	object := store.get(key, '')!
	if object.status == .missing {
		return error_with_code('S3 database ${name} does not exist', 404)
	}
	if object.status != .found {
		return error('unexpected response for S3 database ${name}')
	}
	binding := json2.decode[S3DatabaseBinding](object.data.bytestr())!
	if binding.format_version != 1 {
		return error('unsupported S3 database binding format')
	}
	S3RepositoryPublisher.new(binding.repository_id)!
	return binding
}

pub fn (publisher S3RepositoryPublisher) bind_database(mut store S3PublicationStore, name string) ! {
	key := s3_database_binding_key(name)!
	publisher.read_snapshot(mut store, none)!
	binding := S3DatabaseBinding{ format_version: 1, repository_id: publisher.repository_id }
	status := store.put(key, json2.encode(binding).bytes(), '') or {
		// A lost response can leave the binding present. Retrying a bind with the
		// same repository ID is safe, regardless of whether this read succeeds.
		if current := lookup_s3_database(mut store, name) {
			if current.repository_id == publisher.repository_id {
				return
			}
		}
		return err
	}
	if status == .condition_failed {
		current := lookup_s3_database(mut store, name)!
		if current.repository_id != publisher.repository_id {
			return error_with_code('S3 database ${name} is already bound to another repository',
				409)
		}
	}
}

// read_snapshot returns the previous snapshot when its ETag still matches.
pub fn (publisher S3RepositoryPublisher) read_snapshot(mut store S3PublicationStore, previous ?S3RepositorySnapshot) !S3RepositorySnapshot {
	last := previous or { S3RepositorySnapshot{} }
	if last.etag != '' && last.manifest.repository_id != publisher.repository_id {
		return error('S3 snapshot belongs to a different repository')
	}
	head := store.get('${publisher.root}/HEAD', last.etag)!
	match head.status {
		.not_modified {
			if last.etag == '' {
				return error('S3 returned not modified for an unconditional read')
			}
			return last
		}
		.missing {
			if last.etag != '' {
				return error('S3 repository HEAD disappeared')
			}
			return error_with_code('S3 repository HEAD does not exist', 404)
		}
		.found {
			if head.etag == '' {
				return error('S3 repository HEAD is missing an ETag')
			}
		}
	}
	ref := json2.decode[S3RepositoryHead](head.data.bytestr())!
	manifest := publisher.read_manifest(mut store, ref.digest)!
	return S3RepositorySnapshot{
		etag:     head.etag
		digest:   ref.digest
		manifest: manifest
	}
}

fn (publisher S3RepositoryPublisher) read_manifest(mut store S3PublicationStore, digest string) !S3RepositoryManifest {
	if !valid_s3_digest(digest) {
		return error('invalid S3 manifest digest')
	}
	record := store.get('${publisher.root}/manifests/${digest}.json', '')!
	if record.status != .found || sha256.sum(record.data).hex() != digest {
		return error('missing or corrupt S3 manifest ${digest}')
	}
	manifest := json2.decode[S3RepositoryManifest](record.data.bytestr())!
	if manifest.format_version != 1 || manifest.repository_id != publisher.repository_id
		|| manifest.publication_id == '' || manifest.version == 0
		|| !valid_branch_name(manifest.default_branch) || manifest.default_branch !in manifest.branches
		|| (manifest.version == 1 && manifest.parent != '')
		|| (manifest.version > 1 && !valid_s3_digest(manifest.parent)) {
		return error('invalid S3 manifest ${digest}')
	}
	return manifest
}

fn valid_s3_digest(value string) bool {
	return value.len == 64 && value.bytes().all(it.is_digit() || (it >= `a` && it <= `f`))
}

pub fn (publisher S3RepositoryPublisher) upload_object(mut store S3PublicationStore, data []u8) !string {
	digest := sha256.sum(data).hex()
	status := store.put('${publisher.root}/objects/${digest}', data, '')!
	if status == .condition_failed {
		publisher.read_object(mut store, digest)!
	}
	return digest
}

pub fn (publisher S3RepositoryPublisher) read_object(mut store S3PublicationStore, digest string) ![]u8 {
	data, found := publisher.find_object(mut store, digest)!
	if !found {
		return error('missing or corrupt S3 object ${digest}')
	}
	return data
}

fn (publisher S3RepositoryPublisher) find_object(mut store S3PublicationStore, digest string) !([]u8, bool) {
	if !valid_s3_digest(digest) {
		return error('invalid S3 object digest')
	}
	object := store.get('${publisher.root}/objects/${digest}', '')!
	if object.status == .missing {
		return []u8{}, false
	}
	if object.status != .found || sha256.sum(object.data).hex() != digest {
		return error('missing or corrupt S3 object ${digest}')
	}
	return object.data, true
}

// Publish after the objects referenced by update have been uploaded and validated.
// The caller owns dependency checks and may retry on a fresh snapshot after 40001.
pub fn (publisher S3RepositoryPublisher) publish(mut store S3PublicationStore, previous ?S3RepositorySnapshot, update S3RepositoryUpdate) !S3RepositoryManifest {
	last := previous or { S3RepositorySnapshot{} }
	if last.manifest.version > 0 && (last.manifest.repository_id != publisher.repository_id
		|| last.etag == '' || !valid_s3_digest(last.digest)) {
		return error('invalid base S3 snapshot')
	}
	if !valid_branch_name(update.default_branch) || update.default_branch !in update.branches {
		return error('S3 manifest requires a default branch')
	}
	manifest := S3RepositoryManifest{
		format_version: 1
		repository_id:  publisher.repository_id
		publication_id: rand.uuid_v4()
		parent:         last.digest
		version:        last.manifest.version + 1
		default_branch: update.default_branch
		branches:       update.branches
		catalog:        update.catalog
		object_index:   update.object_index
		sequences:      update.sequences
	}
	data := json2.encode(manifest, escape_unicode: true, time_as_unix: true).bytes()
	digest := sha256.sum(data).hex()
	store.put('${publisher.root}/manifests/${digest}.json', data, '')!
	ref := json2.encode(S3RepositoryHead{ digest: digest },
		escape_unicode: true
		time_as_unix:   true
	).bytes()
	status := store.put('${publisher.root}/HEAD', ref, last.etag) or {
		return publisher.resolve_publication(mut store, manifest, digest)
	}
	if status == .condition_failed {
		return error_with_code('S3 repository HEAD changed during publication', 40001)
	}
	return manifest
}

fn (publisher S3RepositoryPublisher) resolve_publication(mut store S3PublicationStore, candidate S3RepositoryManifest, digest string) !S3RepositoryManifest {
	result := publisher.find_publication(mut store, candidate, digest) or {
		return error_with_code('unknown S3 publication result for ${candidate.publication_id}: ${err.msg()}',
			40003)
	}
	if result {
		return candidate
	}
	return error_with_code('S3 repository HEAD changed during publication', 40001)
}

fn (publisher S3RepositoryPublisher) find_publication(mut store S3PublicationStore, candidate S3RepositoryManifest, digest string) !bool {
	head := publisher.read_snapshot(mut store, none)!
	mut current := head.manifest
	mut current_digest := head.digest
	for current.version > candidate.version {
		number := current.version
		current_digest = current.parent
		current = publisher.read_manifest(mut store, current_digest)!
		if current.version != number - 1 {
			return error('S3 manifest history is discontinuous')
		}
	}
	if current.version < candidate.version {
		return error('S3 HEAD is still on an earlier version')
	}
	return current_digest == digest
}
