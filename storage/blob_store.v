module storage

import crypto.sha256
import encoding.binary
import encoding.hex
import io
import json2
import os

const blob_block_size = 8 * 1024 * 1024
const blob_max_size = i64(5) * 1024 * 1024 * 1024
const blob_manifest_prefix = 'multipart:'
const blob_dir = 'object-blobs'
const blob_magic = [u8(0xff), 0x50, 0x42, 0x01] // PollyDB Blob v1
const blob_ref_size = 45

fn valid_blob_reference(reference string) bool {
	return valid_s3_digest(reference) || (reference.starts_with(blob_manifest_prefix)
		&& valid_s3_digest(reference[blob_manifest_prefix.len..]))
}

struct BlobManifest {
	checksum string
	version int
	size    i64
	blocks  []S3MultipartBlock
}

fn decode_blob_manifest(data []u8) !BlobManifest {
	manifest := json2.decode[BlobManifest](data.bytestr())!
	if manifest.version != 1 || manifest.size < 0 || manifest.size > blob_max_size {
		return error('invalid multipart manifest')
	}
	mut total := i64(0)
	for block in manifest.blocks {
		if !valid_s3_digest(block.digest) || block.size <= 0 || block.size > blob_block_size {
			return error('invalid multipart block')
		}
		total += block.size
	}
	if total != manifest.size {
		return error('invalid multipart manifest length')
	}
	return manifest
}

pub struct BlobRef {
pub:
	digest string
	size   i64
}

fn (ref BlobRef) validate() ! {
	if !valid_blob_reference(ref.digest) || ref.size < 0 || ref.size > blob_max_size
		|| (!ref.digest.starts_with(blob_manifest_prefix) && ref.size > blob_block_size) {
		return error('invalid blob reference')
	}
}

pub fn (ref BlobRef) encode() ![]u8 {
	ref.validate()!
	mut result := []u8{len: blob_ref_size}
	copy(mut result, blob_magic)
	result[4] = u8(ref.digest.starts_with(blob_manifest_prefix))
	binary.little_endian_put_u64(mut result[5..13], u64(ref.size))
	copy(mut result[13..], hex.decode(ref.digest.all_after(':'))!)
	return result
}

pub fn decode_blob_ref(data []u8) !BlobRef {
	if data.len != blob_ref_size || data[..4] != blob_magic || data[4] > 1 {
		return error('invalid blob reference encoding')
	}
	prefix := if data[4] == 1 { blob_manifest_prefix } else { '' }
	ref := BlobRef{prefix + data[13..].hex(), i64(binary.little_endian_u64(data[5..13]))}
	ref.validate()!
	return ref
}

pub struct BlobStore {
	root string
}

pub fn BlobStore.new(root string) BlobStore {
	return BlobStore{root}
}

pub fn (db PersistentDatabase) blob_store() BlobStore {
	return BlobStore.new(db.root_dir)
}

fn (store BlobStore) put_block(data []u8, mut pins BlobPins) !string {
	digest := sha256.sum(data).hex()
	if backend := blob_s3(store.root) {
		pins.protect(digest)
		backend.put(digest, data)!
	} else {
		stage_blob(blob_path(store.root, digest), digest, data)!
	}
	return digest
}

// Write immutable content before publishing a row. Large values share the
// existing multipart manifest format and range reader with the S3 endpoint.
pub fn (store BlobStore) put(data []u8) !BlobRef {
	mut pins := BlobPins{}
	defer { pins.release() }
	return store.put_pinned(data, mut pins)
}

pub fn (store BlobStore) put_pinned(data []u8, mut pins BlobPins) !BlobRef {
	if data.len <= blob_block_size {
		return BlobRef{store.put_block(data, mut pins)!, data.len}
	}
	mut blocks := []S3MultipartBlock{}
	for start := 0; start < data.len; {
		size := if data.len - start > blob_block_size { blob_block_size } else { data.len - start }
		blocks << S3MultipartBlock{store.put_block(data[start..start + size], mut pins)!, size}
		start += size
	}
	manifest := BlobManifest{ version: 1, size: data.len, blocks: blocks }
	digest := store.put_block(json2.encode(manifest).bytes(), mut pins)!
	return BlobRef{blob_manifest_prefix + digest, data.len}
}

pub fn (store BlobStore) get(ref BlobRef) ![]u8 {
	return store.read_range(ref, 0, ref.size)
}

fn blob_path(root string, digest string) string {
	return os.join_path(repository_layout_dir(root), blob_dir, digest)
}

fn read_blob_block(root string, digest string, size i64) ![]u8 {
	if !valid_s3_digest(digest) {
		return error('invalid object digest')
	}
	path := blob_path(root, digest)
	// Pre-existing local objects are still authoritative for their digest.
	// Online pruning can unlink the local file immediately before open.
	data := os.read_bytes(path) or {
		if os.exists(path) { return err }
		backend := blob_s3(root) or { return error('missing local blob: ' + digest) }
		remote := backend.read(digest)!
		if size >= 0 && remote.len != size {
			return error('invalid S3 blob length')
		}
		return remote
	}
	if (size >= 0 && data.len != size) || sha256.sum(data).hex() != digest {
		return error('object blob failed integrity verification')
	}
	return data
}

fn stage_blob(path string, digest string, data []u8) ! {
	if !os.is_file(path) {
		write_blob_atomic(path, data)!
	} else if sha256.sum(os.read_bytes(path)!).hex() != digest {
		return error('existing object blob failed integrity verification')
	}
}

fn write_blob_atomic(path string, data []u8) ! {
	atomic_write_bytes(path, data)!
	// Sync the link to the immutable file and to its directory before publishing the commit.
	$if darwin || linux {
		directory := os.dir(path)
		for parent in [directory, os.dir(directory)] {
			mut file := os.open(parent)!
			defer { file.close() }
			chunk_store_fsync_fd(file.fd)!
		}
	}
}

struct BlobReadChunk {
	digest string
	size   i64
	start  int
	end    int
}

pub struct BlobReadPlan {
	root   string
	chunks []BlobReadChunk
}

pub fn (store BlobStore) plan_range(object BlobRef, start i64, end i64) !BlobReadPlan {
	root := store.root
	object.validate()!
	if start < 0 || end < start || end > object.size {
		return error('invalid object range')
	}
	if !object.digest.starts_with(blob_manifest_prefix) {
		return BlobReadPlan{
			root:   root
			chunks: [BlobReadChunk{object.digest, object.size, int(start), int(end)}]
		}
	}
	digest := object.digest[blob_manifest_prefix.len..]
	manifest := decode_blob_manifest(read_blob_block(root, digest, -1)!)!
	if manifest.size != object.size {
		return error('multipart object size does not match its manifest')
	}
	mut chunks := []BlobReadChunk{}
	mut offset := i64(0)
	for block in manifest.blocks {
		limit := offset + block.size
		if offset < end && limit > start {
			a := if start > offset { int(start - offset) } else { 0 }
			b := if end < limit { int(end - offset) } else { block.size }
			chunks << BlobReadChunk{block.digest, i64(block.size), a, b}
		}
		offset = limit
		if offset >= end {
			break
		}
	}
	return BlobReadPlan{ root: root, chunks: chunks }
}

pub fn (plan BlobReadPlan) write_to(mut writer io.Writer) ! {
	for chunk in plan.chunks {
		data := read_blob_block(plan.root, chunk.digest, chunk.size)!
		mut offset := chunk.start
		for offset < chunk.end {
			written := writer.write(data[offset..chunk.end])!
			if written <= 0 {
				return error('short write while returning blob')
			}
			offset += written
		}
	}
}

pub fn (store BlobStore) read_range(object BlobRef, start i64, end i64) ![]u8 {
	if start < 0 || end < start || end - start > max_int {
		return error('blob range too large to materialize')
	}
	root := store.root
	plan := store.plan_range(object, start, end)!
	mut result := []u8{cap: int(end - start)}
	for chunk in plan.chunks {
		data := read_blob_block(root, chunk.digest, chunk.size)!
		result << data[chunk.start..chunk.end]
	}
	return result
}
