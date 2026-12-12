module storage

import crypto.md5
import crypto.sha256
import io
import os
import time

pub const s3_endpoint_table_name = '_polly_s3_objects'
const s3_endpoint_blob_dir = 'object-blobs'

pub struct S3EndpointObject {
pub:
	key          string
	digest       string
	etag         string
	content_type string
	size         i64
	modified     i64
}

pub struct S3EndpointPutResult {
pub:
	etag       string
	commit_cid string
}

pub struct S3EndpointPut {
pub:
	key          string
	content_type string
	actor        string
	if_match     string
	create_only  bool
	data         []u8
}

fn s3_endpoint_table_spec() !TypedTableSpec {
	table := TableDef.new(s3_endpoint_table_name, [
		ColumnDef.new('key', .string_, false)!,
		ColumnDef.new('blob', .string_, false)!,
		ColumnDef.new('etag', .string_, false)!,
		ColumnDef.new('content_type', .string_, false)!,
		ColumnDef.new('size', .i64_, false)!,
		ColumnDef.new('modified', .i64_, false)!,
	], ['key'])!
	return TypedTableSpec.new(table, [])
}

fn s3_endpoint_object(row TypedSchemaRow) !S3EndpointObject {
	key := row.data.get('key')!
	blob := row.data.get('blob')!
	etag := row.data.get('etag')!
	content_type := row.data.get('content_type')!
	size := row.data.get('size')!
	modified := row.data.get('modified')!
	if key is string && blob is string && etag is string && content_type is string
		&& size is i64 && modified is i64 && s3_endpoint_valid_reference(blob)
		&& key == row.primary_key.bytestr() && s3_endpoint_valid_etag(etag)
		&& size >= 0 && !content_type.contains_any('\r\n') {
		return S3EndpointObject{key, blob, '"' + etag + '"', content_type, size, modified}
	}
	return error('invalid S3 object index row')
}

pub fn (mut db PersistentDatabase) s3_endpoint_snapshot(branch string, cid string) !string {
	if cid != '' {
		if !valid_s3_digest(cid) {
			return error_with_code('invalid commit', 404)
		}
		db.engine.commit_by_cid(cid) or { return error_with_code('commit not found', 404) }
		return cid
	}
	if !db.has_branch(branch) {
		return error_with_code('branch not found', 404)
	}
	return db.branch(branch)!.commit_cid
}

pub fn (mut db PersistentDatabase) s3_endpoint_object(cid string, key string) !S3EndpointObject {
	if cid == '' || !db.has_table(s3_endpoint_table_name) {
		return error_with_code('object not found', 404)
	}
	mut reader := db.snapshot_table_reader_for_commit(cid, s3_endpoint_table_name)!
	if reader.root_cid == '' {
		return error_with_code('object not found', 404)
	}
	row := reader.get_row(key.bytes()) or {
		if err.msg().starts_with('key not found:') {
			return error_with_code('object not found', 404)
		}
		return err
	}
	return s3_endpoint_object(row)
}

// A list scans only the matching part of the immutable directory in bounded batches.
pub fn (mut db PersistentDatabase) s3_endpoint_scan(cid string, start string, limit int) ![]S3EndpointObject {
	if cid == '' || !db.has_table(s3_endpoint_table_name) {
		return []
	}
	mut reader := db.snapshot_table_reader_for_commit(cid, s3_endpoint_table_name)!
	if reader.root_cid == '' {
		return []
	}
	rows := reader.scan_rows_from(start.bytes(), limit)!
	return rows.map(s3_endpoint_object(it)!)
}

fn s3_endpoint_blob_path(root string, digest string) string {
	return os.join_path(repository_layout_dir(root), s3_endpoint_blob_dir, digest)
}

fn s3_endpoint_valid_reference(reference string) bool {
	return valid_s3_digest(reference) || (reference.starts_with(s3_multipart_prefix)
		&& valid_s3_digest(reference[s3_multipart_prefix.len..]))
}

fn s3_endpoint_valid_etag(etag string) bool {
	parts := etag.split('-')
	return parts.len in [1, 2] && parts[0].len == 32 && parts[0].bytes().all(it.is_hex_digit())
		&& (parts.len == 1 || (parts[1].int() in 1 .. 10001 && parts[1].bytes().all(it.is_digit())))
}

fn read_s3_endpoint_content(root string, digest string, size i64) ![]u8 {
	if !valid_s3_digest(digest) {
		return error('invalid object digest')
	}
	data := os.read_bytes(s3_endpoint_blob_path(root, digest))!
	if (size >= 0 && data.len != size) || sha256.sum(data).hex() != digest {
		return error('object blob failed integrity verification')
	}
	return data
}

pub fn read_s3_endpoint_blob(root string, object S3EndpointObject) ![]u8 {
	return read_s3_endpoint_range(root, object, 0, object.size)
}

struct S3EndpointReadChunk {
	digest string
	size   i64
	start  int
	end    int
}

pub struct S3EndpointReadPlan {
	root   string
	chunks []S3EndpointReadChunk
}

pub fn plan_s3_endpoint_range(root string, object S3EndpointObject, start i64, end i64) !S3EndpointReadPlan {
	if start < 0 || end < start || end > object.size {
		return error('invalid object range')
	}
	if !object.digest.starts_with(s3_multipart_prefix) {
		return S3EndpointReadPlan{
			root:   root
			chunks: [S3EndpointReadChunk{object.digest, object.size, int(start), int(end)}]
		}
	}
	digest := object.digest[s3_multipart_prefix.len..]
	manifest := decode_s3_multipart_manifest(read_s3_endpoint_content(root, digest, -1)!)!
	if manifest.size != object.size {
		return error('multipart object size does not match its manifest')
	}
	mut chunks := []S3EndpointReadChunk{}
	mut offset := i64(0)
	for block in manifest.blocks {
		limit := offset + block.size
		if offset < end && limit > start {
			a := if start > offset { int(start - offset) } else { 0 }
			b := if end < limit { int(end - offset) } else { block.size }
			chunks << S3EndpointReadChunk{block.digest, i64(block.size), a, b}
		}
		offset = limit
		if offset >= end {
			break
		}
	}
	return S3EndpointReadPlan{ root: root, chunks: chunks }
}

pub fn (plan S3EndpointReadPlan) write_to(mut writer io.Writer) ! {
	for chunk in plan.chunks {
		data := read_s3_endpoint_content(plan.root, chunk.digest, chunk.size)!
		mut offset := chunk.start
		for offset < chunk.end {
			written := writer.write(data[offset..chunk.end])!
			if written <= 0 {
				return error('short write while returning S3 object')
			}
			offset += written
		}
	}
}

pub fn read_s3_endpoint_range(root string, object S3EndpointObject, start i64, end i64) ![]u8 {
	plan := plan_s3_endpoint_range(root, object, start, end)!
	mut result := []u8{cap: int(end - start)}
	for chunk in plan.chunks {
		data := read_s3_endpoint_content(root, chunk.digest, chunk.size)!
		result << data[chunk.start..chunk.end]
	}
	return result
}

pub fn (mut db PersistentDatabase) s3_endpoint_put(branch string, input S3EndpointPut) !S3EndpointPutResult {
	if input.data.len > s3_seed_part_size {
		return error_with_code('object exceeds upload limit', 413)
	}
	digest := sha256.sum(input.data).hex()
	return db.s3_endpoint_commit(branch, input, digest, md5.sum(input.data).hex(),
		i64(input.data.len), none)
}

// An empty result means the key was already absent and no commit was created.
pub fn (mut db PersistentDatabase) s3_endpoint_delete(branch string, key string, actor string, if_match string) !string {
	if !db.has_branch(branch) {
		return error_with_code('branch not found', 404)
	}
	if !db.has_table(s3_endpoint_table_name) {
		if if_match != '' {
			return error_with_code('object not found', 404)
		}
		return ''
	}
	session := db.open_session(branch)!
	mut tx := session.begin_working_set(mut db)!
	current := s3_endpoint_working_row(tx, key)!
	if current.primary_key.len == 0 {
		if if_match != '' {
			return error_with_code('object not found', 404)
		}
		return ''
	}
	if if_match != '' && if_match != '*' && if_match != s3_endpoint_object(current)!.etag {
		return error_with_code('object precondition failed', 412)
	}
	tx.delete_row(s3_endpoint_table_name, key.bytes(), ChunkConfig.default())!
	result := tx.commit(mut db, CommitMeta{
		author:    actor
		message:   'DeleteObject ${key}'
		timestamp: time.utc().unix()
	})!
	return result.update.branch.commit_cid
}

fn s3_endpoint_working_row(tx TransactionSession, key string) !TypedSchemaRow {
	if tx.working_set.transaction().current_tree().root.cid == '' {
		return TypedSchemaRow{}
	}
	return tx.get_row(s3_endpoint_table_name, key.bytes()) or {
		if err.msg().starts_with('key not found:') || err.msg().starts_with('lower bound not found:') {
			return TypedSchemaRow{}
		}
		return err
	}
}

fn (mut db PersistentDatabase) s3_endpoint_commit(branch string, input S3EndpointPut, digest string, etag string, size i64, receipt ?S3MultipartReceipt) !S3EndpointPutResult {
	if !db.has_branch(branch) {
		return error_with_code('branch not found', 404)
	}
	session := db.open_session(branch)!
	mut tx := session.begin_working_set(mut db)!
	if !db.has_table(s3_endpoint_table_name) {
		tx.stage_identified_table(s3_endpoint_table_spec()!)!
	}
	current := if input.create_only || input.if_match != '' {
		s3_endpoint_working_row(tx, input.key)!
	} else {
		TypedSchemaRow{}
	}
	exists := current.primary_key.len > 0
	if (input.create_only && exists) || (input.if_match != '' && (!exists
		|| (input.if_match != '*' && input.if_match != s3_endpoint_object(current)!.etag))) {
		return error_with_code('object precondition failed', 412)
	}
	if receipt == none {
		stage_s3_endpoint_blob(s3_endpoint_blob_path(db.root_dir, digest), digest, input.data)!
	}
	modified := time.utc().unix()
	mut row := TypedRowData.new()
	row.set('key', input.key)
	row.set('blob', digest)
	row.set('etag', etag)
	row.set('content_type', input.content_type)
	row.set('size', size)
	row.set('modified', modified)
	cfg := ChunkConfig.default()
	tx.put_row(s3_endpoint_table_name, input.key.bytes(), row, cfg)!
	operation := if receipt != none { 'CompleteMultipartUpload' } else { 'PutObject' }
	result := tx.commit_with_multipart_receipt(mut db, CommitMeta{
		author:    input.actor
		message:   '${operation} ${input.key}'
		timestamp: modified
	}, receipt)!
	return S3EndpointPutResult{
		etag:       '"' + etag + '"'
		commit_cid: result.update.branch.commit_cid
	}
}

fn stage_s3_endpoint_blob(path string, digest string, data []u8) ! {
	if !os.is_file(path) {
		stage_s3_endpoint_blob_session(path, data)!
	} else if sha256.sum(os.read_bytes(path)!).hex() != digest {
		return error('existing object blob failed integrity verification')
	}
}

fn stage_s3_endpoint_blob_session(path string, data []u8) ! {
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

// Decode only rows belonging to the reserved object directory during CID sync.
fn s3_endpoint_sync_blob(codec TypedRowCodec, encoded []u8) !string {
	row := codec.decode_projected(encoded, ['blob'])!
	value := row.get('blob')!
	if value is string && s3_endpoint_valid_reference(value) {
		return value
	}
	return error('invalid S3 object blob field')
}

fn (mut plan S3SyncPlan) copy_s3_endpoint_blobs(mut source S3SyncSide, mut target S3SyncSide, source_files []S3SeedFile, mut target_files []S3SeedFile) ! {
	if plan.object_blobs.len == 0 {
		return
	}
	mut available := map[string]S3SeedFile{}
	for file in source_files {
		available[file.path] = file
	}
	mut existing := map[string]S3SeedFile{}
	mut known_parts := map[string]bool{}
	for file in target_files {
		existing[file.path] = file
		for digest in file.parts {
			known_parts[digest] = true
		}
	}
	mut digests := map[string]bool{}
	for reference in plan.object_blobs.keys().sorted() {
		if reference.starts_with(s3_multipart_prefix) {
			digest := reference[s3_multipart_prefix.len..]
			file := available['${s3_endpoint_blob_dir}/${digest}'] or {
				return error('missing multipart manifest ${digest}')
			}
			if file.parts != [digest] {
				return error('invalid multipart manifest seed entry')
			}
			data := plan.stage_s3_sidecar_file(mut source, mut target, file, mut existing,
				mut known_parts, mut target_files, true)!
			manifest := decode_s3_multipart_manifest(data)!
			for block in manifest.blocks {
				digests[block.digest] = true
			}
		} else {
			digests[reference] = true
		}
	}
	for digest in digests.keys().sorted() {
		path := '${s3_endpoint_blob_dir}/${digest}'
		file := available[path] or { return error('missing S3 endpoint object ${digest}') }
		expected := if file.size == 0 { []string{} } else { [digest] }
		if file.parts != expected || (file.size == 0 && digest != sha256.sum([]u8{}).hex()) {
			return error('invalid S3 endpoint object index for ${digest}')
		}
		plan.stage_s3_sidecar_file(mut source, mut target, file, mut existing, mut known_parts,
			mut target_files, false)!
	}
}

// A first PutObject can introduce the reserved directory to a repository whose
// user catalog already matches the other side. Keep the normal restrictions for
// any differences beyond this internal table.
fn s3_sync_catalog_for_import(existing []u8, incoming []u8) !CatalogPublication {
	if existing == incoming {
		return CatalogPublication{ expected: existing }
	}
	target_tables, target_projectors, target_capabilities, mut target := catalog_from_data(existing)!
	source_tables, source_projectors, source_capabilities, mut source := catalog_from_data(incoming)!
	if target.multipart_receipts.len == 0 && source.multipart_receipts.len == 0 {
		return s3_sync_user_catalog_for_import(existing, incoming)
	}
	receipts := target.multipart_receipts.clone()
	target.multipart_receipts.clear()
	source.multipart_receipts.clear()
	clean_target := catalog_data(target_tables, target_projectors, target_capabilities, target)
	clean_source := catalog_data(source_tables, source_projectors, source_capabilities, source)
	publication := s3_sync_user_catalog_for_import(clean_target, clean_source)!
	if publication.updated.len == 0 {
		return CatalogPublication{ expected: existing }
	}
	tables, projectors, capabilities, mut metadata := catalog_from_data(publication.updated)!
	metadata.multipart_receipts = receipts
	return CatalogPublication{
		expected: existing
		updated:  catalog_data(tables, projectors, capabilities, metadata)
	}
}

fn s3_sync_user_catalog_for_import(existing []u8, incoming []u8) !CatalogPublication {
	if existing != incoming {
		mut source_tables, source_projectors, source_capabilities, source := catalog_from_data(incoming)!
		mut target_tables, target_projectors, target_capabilities, target := catalog_from_data(existing)!
		has_source := s3_endpoint_table_name in source_tables
		has_target := s3_endpoint_table_name in target_tables
		if has_source != has_target {
			actual := if has_source {
				source_tables[s3_endpoint_table_name]
			} else {
				target_tables[s3_endpoint_table_name]
			}
			expected := s3_endpoint_table_spec()!
			layout := catalog_data({
				s3_endpoint_table_name: actual
			}, {}, {}, CatalogMetadata{})
			fixed := catalog_data({
				s3_endpoint_table_name: expected
			}, {}, {}, CatalogMetadata{})
			source_tables.delete(s3_endpoint_table_name)
			target_tables.delete(s3_endpoint_table_name)
			without_source := catalog_data(source_tables, source_projectors, source_capabilities, source)
			without_target := catalog_data(target_tables, target_projectors, target_capabilities, target)
			if layout == fixed && without_source == without_target {
				return CatalogPublication{
					expected: existing
					updated:  if has_source { incoming } else { []u8{} }
				}
			}
		}
	}
	return catalog_for_repository_import(existing, incoming)
}

pub struct S3EndpointDelete {
pub:
	key      string
	if_match string
}

pub fn (mut db PersistentDatabase) s3_endpoint_delete_batch(branch string, objects []S3EndpointDelete, actor string) !(string, []int) {
	if !db.has_branch(branch) {
		return error_with_code('branch not found', 404)
	}
	mut statuses := []int{len: objects.len}
	session := db.open_session(branch)!
	mut tx := session.begin_working_set(mut db)!
	mut keys := [][]u8{}
	mut seen := map[string]bool{}
	for i, object in objects {
		row := if db.has_table(s3_endpoint_table_name) {
			s3_endpoint_working_row(tx, object.key)!
		} else {
			TypedSchemaRow{}
		}
		if row.primary_key.len == 0 {
			if object.if_match != '' {
				statuses[i] = 404
			}
			continue
		}
		if object.if_match != '' && object.if_match != '*'
			&& s3_endpoint_object(row)!.etag != object.if_match {
			statuses[i] = 412
			continue
		}
		if object.key !in seen {
			keys << object.key.bytes()
			seen[object.key] = true
		}
	}
	if keys.len == 0 {
		return '', statuses
	}
	tx.delete_rows(s3_endpoint_table_name, keys, ChunkConfig.default())!
	result := tx.commit(mut db, CommitMeta{
		author:    actor
		message:   'DeleteObjects (${keys.len} objects)'
		timestamp: time.utc().unix()
	})!
	return result.update.branch.commit_cid, statuses
}
