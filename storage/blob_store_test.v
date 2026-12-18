module storage

import crypto.sha256
import os
import time

fn test_blob_store_shares_s3_bytes_and_verifies_integrity() ! {
	root := os.join_path(os.temp_dir(), 'blob-share-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := PersistentDatabase.init(root, 'main')!
	defer { db.close() or {} }
	store := db.blob_store()
	data := [u8(0), 128, 255, 0]
	put := db.s3_endpoint_put('main', S3EndpointPut{ key: 'example.bin', actor: 'test', data: data })!
	object := db.s3_endpoint_object(put.commit_cid, 'example.bin')!
	ref := store.put(data)!
	assert ref.digest == sha256.sum(data).hex()
	assert ref.digest == object.digest
	assert os.ls(os.dir(blob_path(root, ref.digest)))!.len == 1
	assert store.get(ref)! == data
	assert read_s3_endpoint_blob(root, object)! == data
	os.write_file_array(blob_path(root, ref.digest), [u8(0), 1, 2, 3])!
	if _ := store.get(ref) {
		assert false
	}
	if _ := store.put(data) {
		assert false
	}
	if _ := store.get(BlobRef{'../nodes.chunk', 1}) {
		assert false
	}
}

fn test_blob_manifest_and_historical_reference() ! {
	root := os.join_path(os.temp_dir(), 'blob-range-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	store := BlobStore.new(root)
	mut data := []u8{len: blob_block_size + 5, init: 42}
	data[blob_block_size] = 0
	ref := store.put(data)!
	assert ref.digest.starts_with(blob_manifest_prefix)
	assert store.read_range(ref, blob_block_size - 2, blob_block_size + 2)! == [
		u8(42),
		42,
		0,
		42,
	]
	assert store.get(ref)! == data
	assert store.read_range(ref, ref.size, ref.size)!.len == 0
	if _ := store.read_range(ref, -1, 1) {
		assert false
	}
	if _ := store.read_range(ref, 0, ref.size + 1) {
		assert false
	}
	table := TableDef.new('files', [ColumnDef.new('id', .i64_, false)!,
		ColumnDef.new('content', .blob_, true)!], ['id'])!
	codec := TypedRowCodec.new(table)
	mut row := TypedRowData.new()
	row.set('id', i64(1))
	row.set('content', ref)
	encoded := codec.encode(row)!
	assert encoded.len == 4 + 2 * 5 + 8 + blob_ref_size
	assert (codec.decode(encoded)!.get('content')! as BlobRef) == ref
	_, blobs := s3_sync_row_refs(encoded)
	assert blobs == [ref.digest]
	if _ := decode_blob_ref(ref.encode()![..44]) {
		assert false
	}
}

fn test_blob_download_ticket_binds_root_commit_and_reference() ! {
	root := os.join_path(os.temp_dir(), 'blob-download-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	store := BlobStore.new(root)
	ref := store.put([u8(1), 2, 3])!
	cid := 'a'.repeat(64)
	ticket := store.download_ticket(ref, cid)!
	assert store.download_ref(ticket, cid)! == ref
	if _ := store.download_ref(ticket, 'b'.repeat(64)) {
		assert false
	}
	if _ := BlobStore.new(os.temp_dir()).download_ref(ticket, cid) {
		assert false
	}
	if _ := store.download_ref('0' + ticket[1..], cid) {
		assert false
	}
	expired := ref.encode()!.hex() + '.1'
	if _ := store.download_ref(expired + '.' + store.download_mac(cid, expired), cid) {
		assert false
	}
}
