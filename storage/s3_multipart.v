module storage

import crypto.md5
import crypto.sha256
import encoding.hex
import json2
import io
import os
import rand
import time

pub const s3_multipart_max_part_size = 128 * 1024 * 1024
pub const s3_multipart_max_object_size = blob_max_size
const s3_multipart_min_part_size = 5 * 1024 * 1024
const s3_multipart_attempts = 16

pub struct S3MultipartTarget {
pub:
	branch string
	key    string
	actor  string
}

pub struct S3MultipartBlock {
pub:
	digest string
	size   int
}

pub struct S3MultipartPart {
pub:
	number   int
	etag     string
	size     int
	modified i64
	blocks   []S3MultipartBlock
}

pub struct S3MultipartSelection {
pub:
	number int
	etag   string
}

pub struct S3MultipartComplete {
pub:
	parts       []S3MultipartSelection
	if_match    string
	create_only bool
}

pub struct S3MultipartReceipt {
pub:
	id         string
	request    string
	etag       string
	commit_cid string
	rejected   bool
	expired    bool
}

pub struct S3MultipartSession {
pub:
	id              string
	target          S3MultipartTarget
	content_type    string
	initiated       i64
	session_staging bool
	blob_backend string
mut:
	blob_secret string
	blob_checksum string
	expires_at       i64
	completing_until i64
	state            string
	parts            map[string]S3MultipartPart
	request          string
	completion       S3MultipartComplete
	selected         []S3MultipartPart
}

pub struct S3MultipartRepository {
	root string
mut:
	remote ?S3MountedRepository
}

pub fn S3MultipartRepository.new(root string, remote ?S3MountedRepository) S3MultipartRepository {
	return S3MultipartRepository{ root: root, remote: remote }
}

fn (repository S3MultipartRepository) session_path(id string) string {
	return os.join_path(repository_layout_dir(repository.root), 'multipart', 'uploads', id + '.json')
}

fn (remote S3MountedRepository) multipart_session_key(id string) string {
	return remote.publisher.root + '/multipart/uploads/' + id + '.json'
}

fn (mut repository S3MultipartRepository) read_session(id string) !(S3MultipartSession, string) {
	if id.len != 32 || !id.bytes().all(it.is_hex_digit()) {
		return error_with_code('upload does not exist', 404)
	}
	mut etag := ''
	data := if mut remote := repository.remote {
		result := remote.store.get(remote.multipart_session_key(id), '')!
		if result.status != .found || result.etag == '' {
			return error_with_code('upload does not exist', 404)
		}
		etag = result.etag
		result.data.bytestr()
	} else {
		path := repository.session_path(id)
		if !os.is_file(path) {
			return error_with_code('upload does not exist', 404)
		}
		os.read_file(path)!
	}
	session := json2.decode[S3MultipartSession](data)!
	if session.id != id {
		return error_with_code('upload does not exist', 404)
	}
	return session, etag
}

// Only resolve the target for the authenticated initiator. upload_file
// checks the complete target and session state again before saving the part.
pub fn (mut repository S3MultipartRepository) part_target(id string, actor string) !S3MultipartTarget {
	session, _ := repository.read_session(id)!
	if session.target.actor != actor || session.state != 'open' || session.has_expired(time.utc().unix()) {
		return error_with_code('upload does not exist', 404)
	}
	return session.target
}

fn (mut repository S3MultipartRepository) load_session(id string, target S3MultipartTarget) !(S3MultipartSession, string) {
	session, etag := repository.read_session(id)!
	if session.target != target || session.state in ['aborted', 'expired'] || session.has_expired(time.utc().unix()) {
		return error_with_code('upload does not exist', 404)
	}
	if session.blob_backend != blob_backend_id(repository.root) {
		return error_with_code('multipart blob backend changed', 409)
	}
	return session, etag
}

fn (session S3MultipartSession) has_expired(now i64) bool {
	expiry := if session.expires_at > 0 {
		session.expires_at
	} else if session.initiated > 0 {
		session.initiated + 86400
	} else {
		i64(0)
	}
	return session.state in ['open','sealed'] && expiry > 0 && expiry <= now
}

fn (mut repository S3MultipartRepository) save_session(session S3MultipartSession, etag string) !bool {
	data := json2.encode(session).bytes()
	if mut remote := repository.remote {
		return remote.store.put(remote.multipart_session_key(session.id), data, etag)! == .written
	}
	path := repository.session_path(session.id)
	write_blob_atomic(path, data)!
	return true
}

pub fn (mut repository S3MultipartRepository) create(target S3MultipartTarget, content_type string, ttl i64) !string {
	id := rand.uuid_v4().replace('-', '')
	session := S3MultipartSession{ id: id, target: target, content_type: content_type, initiated: time.utc().unix(), session_staging: true, blob_backend: blob_backend_id(repository.root), expires_at: time.utc().unix() + ttl, state: 'open' }
	if !repository.save_session(session, '')! {
		return error('could not allocate unique upload ID')
	}
	return id
}

pub fn (mut repository S3MultipartRepository) list(id string, target S3MultipartTarget) ![]S3MultipartPart {
	session, _ := repository.load_session(id, target)!
	if session.state == 'completing' {
		receipt := if mut remote := repository.remote {
			base := remote.publisher.read_snapshot(mut remote.store, none)!
			remote.multipart_receipt(base, id)!
		} else {
			s3_multipart_read_receipt(repository.root, target.branch, id)!
		}
		if receipt.id != '' {
			return error_with_code('upload does not exist', 404)
		}
	}
	mut parts := session.parts.values()
	parts.sort(a.number < b.number)
	return parts
}

fn s3_multipart_staging_path(root string, id string, digest string) string {
	return os.join_path(repository_layout_dir(root), 'multipart', 'parts', id, digest)
}

fn (remote S3MountedRepository) multipart_staging_prefix(id string) string {
	return remote.publisher.root + '/multipart/parts/' + id + '/'
}

fn (mut repository S3MultipartRepository) save_block(session S3MultipartSession, digest string, data []u8) !S3MultipartBlock {
	if mut remote := repository.remote {
		if session.session_staging {
			key := remote.multipart_staging_prefix(session.id) + digest
			// Avoid sending a duplicate large body if the staged block already exists.
			existing := remote.store.get(key, '')!
			if existing.status == .missing {
				remote.store.put(key, data, '') or {
					// A concurrent part upload may have staged the same digest.
					duplicate := remote.store.get(key, '') or { return err }
					if duplicate.status != .found || sha256.sum(duplicate.data).hex() != digest {
						return err
					}
					S3WriteStatus.condition_failed
				}
			} else if existing.status != .found || sha256.sum(existing.data).hex() != digest {
				return error('staged S3 multipart block is corrupt')
			}
		} else {
			remote.publisher.upload_object(mut remote.store, data)!
		}
	} else if backend := blob_s3(repository.root) {
		// Acknowledge a part only after the immutable block is durable.
		backend.put(digest, data)!
	} else {
		path := if session.session_staging {
			s3_multipart_staging_path(repository.root, session.id, digest)
		} else {
			blob_path(repository.root, digest)
		}
		stage_blob(path, digest, data)!
	}
	return S3MultipartBlock{ digest: digest, size: data.len }
}

pub fn (mut repository S3MultipartRepository) upload_file(id string, target S3MultipartTarget, number int, path string, size int, md5_hex string) !string {
	if number < 1 || number > 10000 || size < 0 || size > s3_multipart_max_part_size {
		return error_with_code('invalid part number or size', 400)
	}
	session, _ := repository.load_session(id, target)!
	if session.state != 'open' {
		return error_with_code('upload is completing', 409)
	}
	mut file := os.open(path)!
	defer { file.close() }
	mut blocks := []S3MultipartBlock{}
	mut pins := BlobPins{}
	defer { pins.release() }
	mut staged := map[string]S3MultipartBlock{}
	mut buffer := []u8{len: if size < s3_seed_part_size { size } else { s3_seed_part_size }}
	for offset := 0; offset < size; offset += s3_seed_part_size {
		length := if size - offset < buffer.len { size - offset } else { buffer.len }
		mut data := buffer[..length]
		io.read_exact(mut file, mut data)!
		digest := sha256.sum(data).hex()
		block := staged[digest] or {
			if session.blob_backend != '' { pins.protect(digest) }
			saved := repository.save_block(session, digest, data)!
			staged[digest] = saved
			saved
		}
		blocks << block
	}
	part := S3MultipartPart{
		number:   number
		etag:     '"' + md5_hex + '"'
		size:     size
		modified: time.utc().unix()
		blocks:   blocks
	}
	repository.change_session(id, target, S3MultipartChange{ part: part })!
	return part.etag
}

pub fn (mut repository S3MultipartRepository) abort(id string, target S3MultipartTarget) ! {
	repository.change_session(id, target, S3MultipartChange{ abort: true })!
}

struct S3MultipartChange {
	part     S3MultipartPart
	abort    bool
	complete ?S3MultipartComplete
}

fn (mut repository S3MultipartRepository) change_session(id string, target S3MultipartTarget, change S3MultipartChange) !S3MultipartSession {
	if repository.remote == none {
		mut guard := acquire_repository_lock(repository_lock_path(repository.root, 'multipart.lock')!)!
		defer { guard.release() }
		return repository.change_session_attempts(id, target, change)
	}
	return repository.change_session_attempts(id, target, change)
}

fn (mut repository S3MultipartRepository) change_session_attempts(id string, target S3MultipartTarget, change S3MultipartChange) !S3MultipartSession {
	for attempt in 0 .. s3_multipart_attempts {
		mut session, etag := repository.load_session(id, target)!
		if completion := change.complete {
			request := sha256.hexhash(json2.encode(completion))
			if session.state == 'completing' && request == session.request {
				return session
			}
			if session.state != 'open' {
				return error_with_code('upload was frozen with a different completion request', 409)
			}
			session.selected = session.select_parts(completion.parts)!
			session.request = request
			session.completion = completion
			session.state = 'completing'
			session.completing_until = time.utc().unix() + 3600
		} else {
			if session.state != 'open' {
				return error_with_code('upload is completing', 409)
			}
			if change.abort {
				session.state = 'aborted'
				session.parts.clear()
			} else {
				session.parts[change.part.number.str()] = change.part
			}
		}
		if repository.save_session(session, etag)! {
			return session
		}
		s3_sequence_conflict_delay(attempt)
	}
	return error_with_code('upload session changed too often', 409)
}

fn (session S3MultipartSession) select_parts(selection []S3MultipartSelection) ![]S3MultipartPart {
	if selection.len == 0 || selection.len > 10000 {
		return error_with_code('InvalidPart', 400)
	}
	mut selected := []S3MultipartPart{cap: selection.len}
	mut previous := 0
	mut total := i64(0)
	for i, item in selection {
		if item.number <= previous {
			return error_with_code('InvalidPartOrder', 400)
		}
		part := session.parts[item.number.str()] or { return error_with_code('InvalidPart', 400) }
		if part.etag != item.etag {
			return error_with_code('InvalidPart', 400)
		}
		if i < selection.len - 1 && part.size < s3_multipart_min_part_size {
			return error_with_code('EntityTooSmall', 400)
		}
		total += part.size
		if total > s3_multipart_max_object_size {
			return error_with_code('EntityTooLarge', 413)
		}
		selected << part
		previous = item.number
	}
	return selected
}

fn (session S3MultipartSession) object_manifest() !(BlobManifest, string) {
	mut blocks := []S3MultipartBlock{}
	mut size := i64(0)
	mut md5s := []u8{}
	for part in session.selected {
		blocks << part.blocks
		size += part.size
		md5s << hex.decode(part.etag.trim('"'))!
	}
	manifest := BlobManifest{ version: 1, size: size, blocks: blocks }
	return manifest, md5.sum(md5s).hex() + '-' + session.selected.len.str()
}

fn catalog_with_multipart_receipt(data []u8, receipt S3MultipartReceipt) ![]u8 {
	tables, projectors, capabilities, mut metadata := catalog_from_data(data)!
	if receipt.id in metadata.multipart_receipts {
		return error_with_code('multipart receipt already published', 40001)
	}
	metadata.multipart_receipts[receipt.id] = receipt
	return catalog_data(tables, projectors, capabilities, metadata)
}

fn (receipt S3MultipartReceipt) result(request string) !S3EndpointPutResult {
	if receipt.request != request {
		return error_with_code('upload was completed with a different request', 409)
	}
	if receipt.expired {
		return error_with_code('upload does not exist', 404)
	}
	if receipt.rejected {
		return error_with_code('object precondition failed', 412)
	}
	return S3EndpointPutResult{ etag: receipt.etag, commit_cid: receipt.commit_cid }
}

pub fn (mut repository S3MultipartRepository) complete(id string, target S3MultipartTarget, completion S3MultipartComplete) !S3EndpointPutResult {
	session := repository.change_session(id, target, S3MultipartChange{ complete: completion })!
	manifest, etag := session.object_manifest()!
	data := json2.encode(manifest).bytes()
	digest := sha256.sum(data).hex()
	receipt := S3MultipartReceipt{ id: id, request: session.request, etag: '"' + etag + '"' }
	for attempt in 0 .. s3_multipart_attempts {
		result := repository.publish_multipart(session, receipt, manifest, data, digest, etag) or {
			if err.code() != 40001 {
				if previous := repository.completion_receipt(session) {
					if previous.id != '' {
						return previous.result(session.request)
					}
				}
				return err
			}
			s3_sequence_conflict_delay(attempt)
			continue
		}
		return result.result(session.request)
	}
	return error_with_code('repository changed during multipart completion', 409)
}

fn (mut repository S3MultipartRepository) completion_receipt(session S3MultipartSession) !S3MultipartReceipt {
	if mut remote := repository.remote {
		base := remote.publisher.read_snapshot(mut remote.store, none)!
		return remote.multipart_receipt(base, session.id)
	}
	return s3_multipart_read_receipt(repository.root, session.target.branch, session.id)
}

fn (mut repository S3MultipartRepository) publish_multipart(session S3MultipartSession, receipt S3MultipartReceipt, manifest BlobManifest, data []u8, digest string, etag string) !S3MultipartReceipt {
	if mut remote := repository.remote {
		base := remote.publisher.read_snapshot(mut remote.store, none)!
		branch := base.manifest.default_branch
		existing := remote.multipart_receipt(base, session.id)!
		if existing.id != '' {
			return existing
		}
		root := restore_s3_snapshot(mut remote.store, remote.publisher, base, remote.cache)!
		checkout := remote.checkout(root)!
		defer { os.rmdir_all(checkout) or {} }
		mut known := map[string]bool{}
		for block in manifest.blocks {
			if block.digest in known {
				continue
			}
			known[block.digest] = true
			path := blob_path(checkout, block.digest)
			if os.is_file(path) {
				read_blob_block(checkout, block.digest, block.size)!
				continue
			}
			payload := if session.session_staging {
				staged := remote.store.get(remote.multipart_staging_prefix(session.id) + block.digest, '')!
				if staged.status != .found || sha256.sum(staged.data).hex() != block.digest {
					return error('missing or corrupt staged multipart block')
				}
				staged.data
			} else {
				remote.publisher.read_object(mut remote.store, block.digest)!
			}
			if payload.len != block.size {
				return error('multipart block length mismatch')
			}
			if session.session_staging {
				_, found := remote.publisher.find_object(mut remote.store, block.digest)!
				if !found {
					remote.publisher.upload_object(mut remote.store, payload) or {
						_, exists := remote.publisher.find_object(mut remote.store, block.digest) or { return err }
						if !exists {
							return err
						}
						block.digest
					}
				}
			}

			stage_blob(path, block.digest, payload)!
		}
		result := commit_s3_multipart(checkout, branch, session, receipt, manifest, data, digest, etag)!
		remote.publish_checkout_with_known_objects(checkout, base, map[string][]u8{}, known)!
		return result
	}
	return commit_s3_multipart(repository.root, session.target.branch, session, receipt,
		manifest, data, digest, etag)
}

fn (mut remote S3MountedRepository) multipart_receipt(base S3RepositorySnapshot, id string) !S3MultipartReceipt {
	data := remote.publisher.read_object(mut remote.store, base.manifest.catalog)!
	_, _, _, metadata := catalog_from_data(data)!
	return metadata.multipart_receipts[id] or { S3MultipartReceipt{} }
}

fn s3_multipart_read_receipt(root string, branch string, id string) !S3MultipartReceipt {
	mut db := PersistentDatabase.open_published(root, branch)!
	defer { db.close_without_checkpoint() }
	if receipt := db.catalog_metadata.multipart_receipts[id] {
		return receipt
	}
	return S3MultipartReceipt{}
}

fn commit_s3_multipart(root string, default_branch string, session S3MultipartSession, receipt S3MultipartReceipt, manifest BlobManifest, data []u8, digest string, etag string) !S3MultipartReceipt {
	mut db := PersistentDatabase.open_with_journal(root, default_branch)!
	defer { db.close_without_checkpoint() }
	if previous := db.catalog_metadata.multipart_receipts[session.id] {
		return previous
	}
	if session.session_staging && session.blob_backend == '' {
		for block in manifest.blocks {
			path := blob_path(root, block.digest)
			if os.is_file(path) {
				continue
			}
			payload := os.read_bytes(s3_multipart_staging_path(root, session.id, block.digest))!
			if payload.len != block.size || sha256.sum(payload).hex() != block.digest {
				return error('local staged multipart block is corrupt')
			}
			stage_blob(path, block.digest, payload)!
		}
	}

	head := db.branch(session.target.branch)!
	mut pins := BlobPins{}
	defer { pins.release() }
	if session.blob_backend != '' {
		for block in manifest.blocks { pins.protect(block.digest) }
	}
	db.blob_store().put_block(data, mut pins)!
	result := db.s3_endpoint_commit(session.target.branch, S3EndpointPut{
		actor:        session.target.actor
		key:          session.target.key
		content_type: session.content_type
		if_match:     session.completion.if_match
		create_only:  session.completion.create_only
	}, blob_manifest_prefix + digest, etag, manifest.size, receipt) or {
		if err.code() != 412 {
			return err
		}
		rejected := S3MultipartReceipt{ ...receipt, rejected: true }
		updated := catalog_with_multipart_receipt(db.catalog_revision, rejected)!
		db.engine.repository.publish_branch_head(head.name, head.commit_cid, head.commit_cid,
			CatalogPublication{ expected: db.catalog_revision, updated: updated })!
		return rejected
	}
	return S3MultipartReceipt{ ...receipt, commit_cid: result.commit_cid }
}

pub struct S3ActiveUpload {
pub:
	id        string
	branch    string
	key       string
	initiated i64
}

pub fn (mut repository S3MultipartRepository) active_uploads(actor string) ![]S3ActiveUpload {
	mut active := []S3ActiveUpload{}
	mut receipts := map[string]S3MultipartReceipt{}
	if mut remote := repository.remote {
		if remote.store is AwsS3Store {
			store := remote.store as AwsS3Store
			prefix := remote.publisher.root + '/multipart/uploads/'
			for key in store.list_upload_session_keys(prefix)! {
				object := remote.store.get(key, '')!
				if object.status == .found {
					add_active_s3_upload(mut active, object.data.bytestr(), actor)!
				}
			}
		} else {
			return error('multipart session listing requires an S3 listing store')
		}
		base := remote.publisher.read_snapshot(mut remote.store, none)!
		catalog := remote.publisher.read_object(mut remote.store, base.manifest.catalog)!
		_, _, _, metadata := catalog_from_data(catalog)!
		receipts = metadata.multipart_receipts
	} else {
		directory := os.dir(repository.session_path('placeholder'))
		if !os.is_dir(directory) {
			return []
		}
		for filename in os.ls(directory)! {
			if filename.len == 37 && filename.ends_with('.json')
				&& filename[..32].bytes().all(it.is_hex_digit()) {
				data := os.read_file(os.join_path(directory, filename))!
				add_active_s3_upload(mut active, data, actor)!
			}
		}
		mut db := PersistentDatabase.open_published(repository.root, 'main')!
		defer { db.close_without_checkpoint() }
		receipts = db.catalog_metadata.multipart_receipts
	}
	return active.filter(it.id !in receipts)
}

fn add_active_s3_upload(mut active []S3ActiveUpload, data string, actor string) ! {
	session := json2.decode[S3MultipartSession](data)!
	if (actor == '' || session.target.actor == actor) && session.state in ['open', 'completing'] && !session.has_expired(time.utc().unix()) {
		active << S3ActiveUpload{session.id, session.target.branch, session.target.key, session.initiated}
	}
}
