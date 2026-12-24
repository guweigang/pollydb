module storage

import crypto.sha256
import os

// Only copy external content referenced by this branch's reachable history.
// Keep destination blocks pinned through publication, including on hybrid stores.
fn sync_local_sidecars(source string, target string, exchange SyncExchange, mut pins BlobPins) ! {
	codec := TypedRowCodec.new(s3_endpoint_table_spec()!.table)
	prefix := database_table_row_prefix(s3_endpoint_table_name)
	mut refs := map[string]bool{}
	mut docs := map[string]bool{}
	for packet in exchange.packets {
		if packet.kind != .node { continue }
		layout := NodeLayout.from_bytes(packet.data)!
		if layout.kind == .internal { continue }
		for i in 0 .. layout.item_count {
			value := layout.value_view(i)
			if has_prefix_bytes(layout.key_view(i), prefix) {
				digest := s3_endpoint_sync_blob(codec, value)!
				refs[digest] = true
			}
			markdown, blobs := s3_sync_row_refs(value)
			for id in markdown { docs[id] = true }
			for ref in blobs { refs[ref] = true }
		}
	}
	store := BlobStore.new(target)
	mut copied := map[string]bool{}
	for ref, _ in refs {
		digest := ref.all_after(':')
		data := read_blob_block(source, digest, -1)!
		if ref.starts_with(blob_manifest_prefix) {
			manifest := decode_blob_manifest(data)!
			for block in manifest.blocks {
				if block.digest in copied { continue }
				part := read_blob_block(source, block.digest, block.size)!
				if store.put_block(part, mut pins)! != block.digest {
					return error('sync block mismatch')
				}
				copied[block.digest] = true
			}
		}
		if store.put_block(data, mut pins)! != digest { return error('sync blob mismatch') }
	}
	mut chunks := []string{}
	for id, _ in docs {
		raw := os.read_bytes(markdown_source_path(source, id))!
		if sha256.sum(raw).hex() != id[4..] { return error('sync Markdown digest mismatch') }
		stage_blob(markdown_source_path(target, id), id[4..], raw)!
		for path in [markdown_doc_path(source, id), markdown_manifest_path(source, id),
			markdown_occurrence_path(source, id)] {
			if !os.is_file(path) { continue }
			data := os.read_bytes(path)!
			dest := os.join_path(markdown_store_dir(target), os.base(os.dir(path)), os.base(path))
			stage_blob(dest, sha256.sum(data).hex(), data)!
			if path == markdown_doc_path(source, id) {
				chunks << data.bytestr().split_into_lines().filter(it != '')
			}
		}
	}
	mut seen := map[string]bool{}
	for chunks.len > 0 {
		id := chunks.pop()
		if id in seen { continue }
		seen[id] = true
		data := os.read_bytes(markdown_chunk_path(source, id))!
		chunks << s3_sync_markdown_chunk_refs(data)!
		stage_blob(markdown_chunk_path(target, id), sha256.sum(data).hex(), data)!
	}
}
