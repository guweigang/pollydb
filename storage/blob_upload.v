module storage

import crypto.rand
import crypto.sha256
import json2
import os
import time

pub struct BlobUpload {
pub:
	ticket   string
	checksum string
	size     i64
}

// Seal an ordered part list without publishing an object or opening a DB transaction.
pub fn (mut repository S3MultipartRepository) seal_blob(id string, target S3MultipartTarget, completion S3MultipartComplete) !BlobUpload {
	if repository.remote != none { return error_with_code('local BLOB storage required', 400) }
	mut session, etag := repository.load_session(id, target)!
	request := sha256.hexhash(json2.encode(completion))
	if session.state == 'sealed' && session.request == request {
		manifest, _ := session.object_manifest()!
		return BlobUpload{id + session.blob_secret, session.blob_checksum, manifest.size}
	}
	if session.state != 'open' || !session.session_staging {
		return error_with_code('invalid upload state', 409)
	}
	session.selected = session.select_parts(completion.parts)!
	manifest, _ := session.object_manifest()!
	mut hash := $if darwin { new_darwin_blob_hash()! } $else { sha256.new() }
	for block in manifest.blocks {
		hash.write(repository.upload_block(id, block)!)!
	}
	// Hashing can take minutes. Only hold the shared lock while validating
	// the part snapshot and atomically changing the session state.
	mut guard := acquire_repository_lock(repository_lock_path(repository.root, 'multipart.lock')!)!
	defer { guard.release() }
	current, _ := repository.load_session(id, target)!
	if current.state == 'sealed' && current.request == request {
		sealed, _ := current.object_manifest()!
		return BlobUpload{id + current.blob_secret, current.blob_checksum, sealed.size}
	}
	if current.state != 'open' || current.select_parts(completion.parts)! != session.selected {
		return error_with_code('upload changed', 409)
	}
	session.blob_checksum = $if darwin { hash.finish()! } $else { hash.sum([]).hex() }
	session.blob_secret = rand.bytes(32)!.hex()
	session.request = request
	session.state = 'sealed'
	if !repository.save_session(session, etag)! { return error_with_code('upload changed', 409) }
	return BlobUpload{id + session.blob_secret, session.blob_checksum, manifest.size}
}

fn upload_checksum(data []u8) !string {
	$if darwin {
		mut hash := new_darwin_blob_hash()!
		hash.write(data)!
		return hash.finish()
	} $else {
		return sha256.sum(data).hex()
	}
}

fn (repository S3MultipartRepository) upload_block(id string, block S3MultipartBlock) ![]u8 {
	if blob_backend_id(repository.root) != '' {
		return read_blob_block(repository.root, block.digest, block.size)
	}
	data := os.read_bytes(s3_multipart_staging_path(repository.root, id, block.digest))!
	if data.len != block.size || upload_checksum(data)! != block.digest {
		return error('invalid BLOB upload block')
	}
	return data
}

// Tickets remain reusable until expiry so a rolled back transaction can retry.
pub fn (store BlobStore) bind_upload(branch string, ticket string) !BlobRef {
	mut pins := BlobPins{}
	defer { pins.release() }
	return store.bind_pinned(branch, ticket, mut pins)
}

pub fn (store BlobStore) bind_pinned(branch string, ticket string, mut pins BlobPins) !BlobRef {
	if ticket.len != 96 || !ticket.bytes().all(it.is_hex_digit()) {
		return error('invalid BLOB ticket')
	}
	mut repository := S3MultipartRepository.new(store.root, none)
	id := ticket[..32]
	session, _ := repository.read_session(id)!
	if session.blob_backend != blob_backend_id(store.root) || session.state != 'sealed' || session.target.branch != branch || session.blob_secret != ticket[32..] || session.has_expired(time.utc().unix()) {
		return error('invalid or expired BLOB ticket')
	}
	parts, _ := session.object_manifest()!
	manifest := BlobManifest{ ...parts, checksum: session.blob_checksum }
	if session.blob_backend != '' {
		for block in parts.blocks { pins.protect(block.digest) }
		if session.has_expired(time.utc().unix()) { return error('expired BLOB ticket') }
		// The upload already persisted the blocks and sealing verified their order.
		return BlobRef{blob_manifest_prefix + store.put_block(json2.encode(manifest).bytes(), mut pins)!, parts.size}
	}
	// Sealing already verified immutable staging blocks. Link them into
	// the store before syncing the manifest, without copying gigabytes.
	mkdir_storage_path(os.join_path(repository_layout_dir(store.root), blob_dir))!
	mut promoted := map[string]bool{}
	for block in parts.blocks {
		if block.digest in promoted { continue }
		path := blob_path(store.root, block.digest)
		source := s3_multipart_staging_path(store.root, id, block.digest)
		if os.file_size(source) != block.size { return error('missing sealed BLOB block') }
		os.link(source, path) or {
			if os.is_file(path) {
				read_blob_block(store.root, block.digest, block.size)!
			} else {
				stage_blob(path, block.digest, repository.upload_block(id, block)!)!
			}
		}
		promoted[block.digest] = true
	}
	return BlobRef{blob_manifest_prefix + store.put_block(json2.encode(manifest).bytes(), mut pins)!, parts.size}
}

pub fn (store BlobStore) checksum(ref BlobRef) !string {
	ref.validate()!
	if !ref.digest.starts_with(blob_manifest_prefix) { return ref.digest }
	manifest := decode_blob_manifest(read_blob_block(store.root, ref.digest.all_after(':'), -1)!)!
	if manifest.size != ref.size { return error('invalid BLOB size') }
	return manifest.checksum
}
