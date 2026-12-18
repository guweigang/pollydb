module storage

import crypto.sha256

// Typed rows frame each encoded value with a presence flag and its length.
// Inspect the encoded fields so historical rows do not need the current schema.
fn s3_sync_row_refs(data []u8) ([]string, []string) {
	if id := s3_sync_markdown_id(data) {
		return [id], []string{}
	}
	if data.len < 4 {
		return []string{}, []string{}
	}
	count := int(read_u32_le(data[..4]))
	if count < 0 || count > (data.len - 4) / 5 {
		return []string{}, []string{}
	}
	mut cursor := 4
	mut refs := []string{}
	mut blobs := []string{}
	for _ in 0 .. count {
		if data.len - cursor < 5 {
			return []string{}, []string{}
		}
		present := data[cursor]
		length := int(read_u32_le(data[cursor + 1..cursor + 5]))
		cursor += 5
		if present > 1 || length < 0 || length > data.len - cursor || (present == 0 && length != 0) {
			return []string{}, []string{}
		}
		if present == 1 {
			if length == blob_ref_size {
				if ref := decode_blob_ref(data[cursor..cursor + length]) {
					blobs << ref.digest
				}
			} else if id := s3_sync_markdown_id(data[cursor..cursor + length]) {
				refs << id
			}
		}
		cursor += length
	}
	if cursor != data.len { return []string{}, []string{} }
	return refs, blobs
}

fn s3_sync_markdown_id(data []u8) ?string {
	// Current Markdown references contain a source ID and its repeated SHA-256.
	if data.len != 150 || data[0] != markdown_store_version || data[3..7].bytestr() != 'src:' {
		return none
	}
	ref := decode_markdown_ref(data) or { return none }
	if !valid_s3_digest(ref.source_hash) || ref.doc_root_id != 'src:' + ref.source_hash
		|| ref.source_len < 0 || ref.ast_version == 0 {
		return none
	}
	return ref.doc_root_id
}

fn (mut plan S3SyncPlan) copy_s3_sync_markdown(mut source S3SyncSide, mut target S3SyncSide, source_files []S3SeedFile, mut target_files []S3SeedFile) ! {
	if plan.markdown_ids.len == 0 {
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
	mut chunks := []string{}
	for id in plan.markdown_ids.keys().sorted() {
		key := markdown_file_key(id)
		raw := 'markdown/sources/${key}.md'
		if raw !in available {
			return error('missing source Markdown object for ${id}')
		}
		data := plan.stage_s3_sidecar_file(mut source, mut target, available[raw], mut existing,
			mut known_parts, mut target_files, true)!
		if sha256.sum(data).hex() != id[4..] {
			return error('Markdown source hash mismatch for ${id}')
		}
		for path in ['markdown/docs/${key}.txt', 'markdown/manifests/${key}.txt',
			'markdown/occurrences/${key}.txt'] {
			if file := available[path] {
				root := path.starts_with('markdown/docs/')
				contents := plan.stage_s3_sidecar_file(mut source, mut target, file, mut existing,
					mut known_parts, mut target_files, root)!
				if root {
					chunks << contents.bytestr().split_into_lines().filter(it != '')
				}
			}
		}
	}
	mut seen := map[string]bool{}
	for chunks.len > 0 {
		id := chunks.pop()
		if id in seen {
			continue
		}
		seen[id] = true
		path := 'markdown/chunks/${markdown_file_key(id)}.bin'
		file := available[path] or { return error('missing Markdown chunk ${id}') }
		data := plan.stage_s3_sidecar_file(mut source, mut target, file, mut existing,
			mut known_parts, mut target_files, true)!
		chunks << s3_sync_markdown_chunk_refs(data)!
	}
}

fn (mut plan S3SyncPlan) stage_s3_sidecar_file(mut source S3SyncSide, mut target S3SyncSide, file S3SeedFile, mut existing map[string]S3SeedFile, mut known_parts map[string]bool, mut target_files []S3SeedFile, read bool) ![]u8 {
	present := file.path in existing
	if present && (existing[file.path].parts != file.parts || existing[file.path].size != file.size) {
		return error_with_code('target sidecar file differs: ${file.path}', 55000)
	}
	mut buffer := []u8{}
	mut written := u64(0)
	for digest in file.parts {
		known := digest in known_parts || digest in plan.staged
		if !read && known {
			continue
		}
		part := if known {
			target.publisher.read_object(mut target.store, digest)!
		} else {
			source.publisher.read_object(mut source.store, digest)!
		}
		if read {
			buffer << part
			written += u64(part.len)
		}
		if !known {
			target.publisher.upload_object(mut target.store, part)!
			plan.staged[digest] = true
		}
	}
	if read && written != file.size {
		return error('S3 sidecar file size mismatch: ${file.path}')
	}
	if !present {
		existing[file.path] = file
		target_files << file
	}
	return buffer
}

fn s3_sync_markdown_chunk_refs(data []u8) ![]string {
	mut reader := CommitReader{ data: data }
	reader.read_field()! // kind
	count := int(reader.read_u32()!)
	if count < 0 || count > (data.len - reader.cursor) / 4 {
		return error('invalid Markdown chunk reference count')
	}
	mut refs := []string{cap: count}
	for _ in 0 .. count {
		refs << reader.read_field()!.bytestr()
	}
	reader.read_field()! // serialized block
	if reader.cursor != data.len {
		return error('trailing bytes in Markdown chunk')
	}
	return refs
}
