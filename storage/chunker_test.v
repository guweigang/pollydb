module storage

import os

fn test_generate_deterministic_gear_table_matches_const_values() {
	table := generate_deterministic_gear_table()
	assert table.len == 256
	assert table[0] == gear_table[0]
	assert table[64] == gear_table[64]
	assert table[255] == gear_table[255]
}

fn test_rolling_hash_uses_gear_table_update_rule() {
	first := rolling_hash(0, `A`)
	second := rolling_hash(first, `B`)

	assert first == gear_table[int(`A`)]
	assert second == ((gear_table[int(`A`)] << 1) + gear_table[int(`B`)])
}

fn test_chunk_bytes_splits_immediately_after_min_when_mask_matches() {
	cfg := ChunkConfig{
		min_size: 4
		max_size: 8
		mask: 0
	}
	data := []u8{len: 18, init: u8(index)}
	chunks := chunk_bytes(data, cfg) or { panic(err) }

	assert chunks.len == 5
	assert chunks[0].length == 4
	assert chunks[1].length == 4
	assert chunks[2].length == 4
	assert chunks[3].length == 4
	assert chunks[4].length == 2
}

fn test_chunk_bytes_forces_split_at_max_size() {
	cfg := ChunkConfig{
		min_size: 4
		max_size: 8
		mask: u64(0xffffffffffffffff)
	}
	data := []u8{len: 18, init: u8(index)}
	chunks := chunk_bytes(data, cfg) or { panic(err) }

	assert chunks.len == 3
	assert chunks[0].length == 8
	assert chunks[1].length == 8
	assert chunks[2].length == 2
}

fn test_chunk_bytes_uses_single_chunk_below_min_size() {
	data := []u8{len: 1024, init: `x`}
	chunks := chunk_bytes(data, ChunkConfig{}) or { panic(err) }

	assert chunks.len == 1
	assert chunks[0].length == 1024
}

fn test_buffer_manager_chunk_file_matches_in_memory_chunking() {
	cfg := ChunkConfig.default()
	data := []u8{len: 128 * 1024, init: u8(index % 251)}
	path := os.join_path(os.vtmp_dir(), 'pollytree-buffer-manager.bin')
	defer {
		os.rm(path) or {}
	}
	os.write_bytes(path, data) or { panic(err) }
	manager := BufferManager.new(path, 16 * 1024, cfg.max_size) or { panic(err) }

	file_chunks := manager.chunk_file(cfg) or { panic(err) }
	mem_chunks := cfg.chunk_bytes(data) or { panic(err) }

	assert file_chunks.len == mem_chunks.len
	for idx in 0 .. mem_chunks.len {
		assert file_chunks[idx].start == mem_chunks[idx].start
		assert file_chunks[idx].end == mem_chunks[idx].end
		assert file_chunks[idx].length == mem_chunks[idx].length
	}
}

fn test_buffer_manager_chunk_file_cids_match_in_memory_hashes() {
	cfg := ChunkConfig.default()
	data := []u8{len: 64 * 1024, init: u8(index % 251)}
	path := os.join_path(os.vtmp_dir(), 'pollytree-buffer-manager-cids.bin')
	defer {
		os.rm(path) or {}
	}
	os.write_bytes(path, data) or { panic(err) }
	manager := BufferManager.new(path, 16 * 1024, cfg.max_size) or { panic(err) }

	file_chunks := manager.chunk_file_cids(cfg) or { panic(err) }
	mem_chunks := cfg.chunk_bytes(data) or { panic(err) }

	assert file_chunks.len == mem_chunks.len
	for idx in 0 .. mem_chunks.len {
		assert file_chunks[idx].chunk.start == mem_chunks[idx].start
		assert file_chunks[idx].chunk.end == mem_chunks[idx].end
		assert file_chunks[idx].cid == chunk_cid_bytes(data[mem_chunks[idx].start..mem_chunks[idx].end])
	}
}

fn test_chunk_store_roundtrip_from_streaming_cids() {
	cfg := ChunkConfig.default()
	data := []u8{len: 64 * 1024, init: u8(index % 251)}
	data_path := os.join_path(os.vtmp_dir(), 'pollytree-chunk-store-data.bin')
	store_path := os.join_path(os.vtmp_dir(), 'pollytree-chunk-store.bin')
	defer {
		os.rm(data_path) or {}
		os.rm(store_path) or {}
	}
	os.write_bytes(data_path, data) or { panic(err) }
	manager := BufferManager.new(data_path, 16 * 1024, cfg.max_size) or { panic(err) }
	mut store := ChunkStore.open(store_path) or { panic(err) }
	defer {
		store.close()
	}

	chunks := manager.chunk_file_cids_to_store(cfg, mut store) or { panic(err) }
	assert chunks.len > 0
	for chunk in chunks {
		assert store.has(chunk.cid)
		payload := store.get(chunk.cid) or { panic(err) }
		assert payload == data[chunk.chunk.start..chunk.chunk.end]
	}
}

fn test_chunk_store_get_rebuilds_stale_index_snapshot() {
	path := os.join_path(os.vtmp_dir(), 'pollytree-stale-index-rebuild.chunk')
	defer {
		os.rm(path) or {}
		os.rm('${path}.idx') or {}
	}
	first_cid := 'first-record'.bytes()
	second_cid := 'second-record'.bytes()
	first_data := 'alpha'.bytes()
	second_data := 'beta'.bytes()
	mut store := ChunkStore.open(path) or { panic(err) }
	store.put(first_cid, first_data) or { panic(err) }
	store.checkpoint() or { panic(err) }
	store.put(second_cid, second_data) or { panic(err) }
	store.checkpoint_mode(.data_only) or { panic(err) }
	store.close()

	mut reopened := ChunkStore.open(path) or { panic(err) }
	defer {
		reopened.close()
	}
	assert reopened.get(second_cid) or { panic(err) } == second_data
}

fn test_hash_chunks_parallel_matches_sequential() {
	cfg := ChunkConfig.default()
	data := []u8{len: 256 * 1024, init: u8(index % 251)}
	chunks := cfg.chunk_bytes(data) or { panic(err) }
	sequential := hash_chunks(data, chunks)
	parallel := hash_chunks_parallel(data, chunks, 4)

	assert parallel.len == sequential.len
	for idx in 0 .. sequential.len {
		assert parallel[idx].chunk.start == sequential[idx].chunk.start
		assert parallel[idx].chunk.end == sequential[idx].chunk.end
		assert parallel[idx].cid == sequential[idx].cid
	}
}

fn test_buffer_manager_chunk_file_cids_parallel_matches_streaming() {
	cfg := ChunkConfig.default()
	data := []u8{len: 128 * 1024, init: u8(index % 251)}
	path := os.join_path(os.vtmp_dir(), 'pollytree-buffer-manager-parallel-cids.bin')
	defer {
		os.rm(path) or {}
	}
	os.write_bytes(path, data) or { panic(err) }
	manager := BufferManager.new(path, 16 * 1024, cfg.max_size) or { panic(err) }

	sequential := manager.chunk_file_cids(cfg) or { panic(err) }
	parallel := manager.chunk_file_cids_parallel(cfg, 4) or { panic(err) }

	assert parallel.len == sequential.len
	for idx in 0 .. sequential.len {
		assert parallel[idx].chunk.start == sequential[idx].chunk.start
		assert parallel[idx].chunk.end == sequential[idx].chunk.end
		assert parallel[idx].cid == sequential[idx].cid
	}
}

fn test_buffer_manager_chunk_file_cids_to_store_with_workers_roundtrip() {
	cfg := ChunkConfig.default()
	data := []u8{len: 128 * 1024, init: u8(index % 251)}
	data_path := os.join_path(os.vtmp_dir(), 'pollytree-parallel-chunk-store-data.bin')
	store_path := os.join_path(os.vtmp_dir(), 'pollytree-parallel-chunk-store.bin')
	defer {
		os.rm(data_path) or {}
		os.rm(store_path) or {}
	}
	os.write_bytes(data_path, data) or { panic(err) }
	manager := BufferManager.new(data_path, 16 * 1024, cfg.max_size) or { panic(err) }
	mut store := ChunkStore.open(store_path) or { panic(err) }
	defer {
		store.close()
	}

	chunks := manager.chunk_file_cids_to_store_with_workers(cfg, mut store, 4) or { panic(err) }
	assert chunks.len > 0
	for chunk in chunks {
		assert store.has(chunk.cid)
		payload := store.get(chunk.cid) or { panic(err) }
		assert payload == data[chunk.chunk.start..chunk.chunk.end]
	}
}

fn test_buffer_manager_ingest_to_store_count_only() {
	cfg := ChunkConfig.default()
	data := []u8{len: 128 * 1024, init: u8(index % 251)}
	data_path := os.join_path(os.vtmp_dir(), 'pollytree-ingest-store-data.bin')
	store_path := os.join_path(os.vtmp_dir(), 'pollytree-ingest-store.bin')
	defer {
		os.rm(data_path) or {}
		os.rm(store_path) or {}
	}
	os.write_bytes(data_path, data) or { panic(err) }
	manager := BufferManager.new(data_path, 16 * 1024, cfg.max_size) or { panic(err) }
	mut store := ChunkStore.open(store_path) or { panic(err) }
	defer {
		store.close()
	}

	result := manager.ingest_to_store(cfg, ChunkIngestConfig{
		worker_count: 4
		collect_chunks: false
	}, mut store) or { panic(err) }
	assert result.count > 0
	assert result.chunk_cids.len == 0
}

fn test_buffer_manager_ingest_to_store_high_throughput_roundtrip() {
	cfg := ChunkConfig.default()
	data := []u8{len: 192 * 1024, init: u8(index % 251)}
	data_path := os.join_path(os.vtmp_dir(), 'pollytree-ingest-store-high-throughput-data.bin')
	store_path := os.join_path(os.vtmp_dir(), 'pollytree-ingest-store-high-throughput.bin')
	defer {
		os.rm(data_path) or {}
		os.rm(store_path) or {}
	}
	os.write_bytes(data_path, data) or { panic(err) }
	manager := BufferManager.new(data_path, 16 * 1024, cfg.max_size) or { panic(err) }
	mut store := ChunkStore.open_high_throughput(store_path) or { panic(err) }
	defer {
		store.close()
	}

	result := manager.ingest_to_store(cfg, ChunkIngestConfig.high_throughput(), mut store) or {
		panic(err)
	}
	assert result.count > 0
	chunks := manager.chunk_file_cids(cfg) or { panic(err) }
	assert chunks.len == result.count
	for chunk in chunks {
		assert store.has(chunk.cid)
		payload := store.get(chunk.cid) or { panic(err) }
		assert payload == data[chunk.chunk.start..chunk.chunk.end]
	}
}

fn test_chunk_store_reopen_rebuilds_index() {
	cfg := ChunkConfig.default()
	data := []u8{len: 128 * 1024, init: u8(index % 251)}
	data_path := os.join_path(os.vtmp_dir(), 'pollydb-reopen-data.bin')
	store_path := os.join_path(os.vtmp_dir(), 'pollydb-reopen-store.bin')
	defer {
		os.rm(data_path) or {}
		os.rm(store_path) or {}
	}
	os.write_bytes(data_path, data) or { panic(err) }
	manager := BufferManager.new(data_path, 16 * 1024, cfg.max_size) or { panic(err) }
	chunks := manager.chunk_file_cids(cfg) or { panic(err) }
	mut store := ChunkStore.open_high_throughput(store_path) or { panic(err) }
	manager.chunk_file_cids_to_store(cfg, mut store) or { panic(err) }
	store.close()

	mut reopened := ChunkStore.open_high_throughput(store_path) or { panic(err) }
	defer {
		reopened.close()
	}
	assert reopened.has(chunks[0].cid)
	payload := reopened.get(chunks[0].cid) or { panic(err) }
	assert payload == data[chunks[0].chunk.start..chunks[0].chunk.end]
}

fn test_chunk_store_persists_index_snapshot() {
	cfg := ChunkConfig.default()
	data := []u8{len: 96 * 1024, init: u8(index % 251)}
	data_path := os.join_path(os.vtmp_dir(), 'pollydb-index-snapshot-data.bin')
	store_path := os.join_path(os.vtmp_dir(), 'pollydb-index-snapshot-store.bin')
	defer {
		os.rm(data_path) or {}
		os.rm(store_path) or {}
		os.rm('${store_path}.idx') or {}
	}
	os.write_bytes(data_path, data) or { panic(err) }
	manager := BufferManager.new(data_path, 16 * 1024, cfg.max_size) or { panic(err) }
	chunks := manager.chunk_file_cids(cfg) or { panic(err) }
	mut store := ChunkStore.open(store_path) or { panic(err) }
	manager.chunk_file_cids_to_store(cfg, mut store) or { panic(err) }
	store.close()

	assert os.exists('${store_path}.idx')
	mut reopened := ChunkStore.open(store_path) or { panic(err) }
	defer {
		reopened.close()
	}
	assert reopened.has(chunks[0].cid)
}

fn test_chunk_store_checkpoint_persists_sidecar_before_close() {
	cfg := ChunkConfig.default()
	data := []u8{len: 96 * 1024, init: u8(index % 251)}
	data_path := os.join_path(os.vtmp_dir(), 'pollydb-checkpoint-data.bin')
	store_path := os.join_path(os.vtmp_dir(), 'pollydb-checkpoint-store.bin')
	index_path := '${store_path}.idx'
	defer {
		os.rm(data_path) or {}
		os.rm(store_path) or {}
		os.rm(index_path) or {}
	}
	os.write_bytes(data_path, data) or { panic(err) }
	manager := BufferManager.new(data_path, 16 * 1024, cfg.max_size) or { panic(err) }
	chunks := manager.chunk_file_cids(cfg) or { panic(err) }
	mut store := ChunkStore.open(store_path) or { panic(err) }
	manager.chunk_file_cids_to_store(cfg, mut store) or { panic(err) }
	store.checkpoint() or { panic(err) }
	assert os.exists(index_path)
	assert store.has(chunks[0].cid)
	store.close()
}

fn test_chunk_store_falls_back_when_index_snapshot_is_corrupt() {
	cfg := ChunkConfig.default()
	data := []u8{len: 96 * 1024, init: u8(index % 251)}
	data_path := os.join_path(os.vtmp_dir(), 'pollydb-index-corrupt-data.bin')
	store_path := os.join_path(os.vtmp_dir(), 'pollydb-index-corrupt-store.bin')
	index_path := '${store_path}.idx'
	defer {
		os.rm(data_path) or {}
		os.rm(store_path) or {}
		os.rm(index_path) or {}
	}
	os.write_bytes(data_path, data) or { panic(err) }
	manager := BufferManager.new(data_path, 16 * 1024, cfg.max_size) or { panic(err) }
	chunks := manager.chunk_file_cids(cfg) or { panic(err) }
	mut store := ChunkStore.open(store_path) or { panic(err) }
	manager.chunk_file_cids_to_store(cfg, mut store) or { panic(err) }
	store.close()

	os.write_file(index_path, 'corrupt sidecar') or { panic(err) }
	mut reopened := ChunkStore.open(store_path) or { panic(err) }
	defer {
		reopened.close()
	}
	assert reopened.has(chunks[0].cid)
	assert !os.exists(index_path)
}

fn test_chunk_store_falls_back_when_index_snapshot_checksum_mismatches() {
	cfg := ChunkConfig.default()
	data := []u8{len: 96 * 1024, init: u8(index % 251)}
	data_path := os.join_path(os.vtmp_dir(), 'pollydb-index-checksum-data.bin')
	store_path := os.join_path(os.vtmp_dir(), 'pollydb-index-checksum-store.bin')
	index_path := '${store_path}.idx'
	defer {
		os.rm(data_path) or {}
		os.rm(store_path) or {}
		os.rm(index_path) or {}
	}
	os.write_bytes(data_path, data) or { panic(err) }
	manager := BufferManager.new(data_path, 16 * 1024, cfg.max_size) or { panic(err) }
	chunks := manager.chunk_file_cids(cfg) or { panic(err) }
	mut store := ChunkStore.open(store_path) or { panic(err) }
	manager.chunk_file_cids_to_store(cfg, mut store) or { panic(err) }
	store.close()

	mut snapshot := os.read_bytes(index_path) or { panic(err) }
	assert snapshot.len > 24
	snapshot[24] = snapshot[24] ^ u8(0x01)
	os.write_bytes(index_path, snapshot) or { panic(err) }

	mut reopened := ChunkStore.open(store_path) or { panic(err) }
	defer {
		reopened.close()
	}
	assert reopened.has(chunks[0].cid)
	assert !os.exists(index_path)
}

fn test_chunk_store_reuses_snapshot_and_preserves_append_order() {
	root := os.join_path(os.vtmp_dir(), 'polly-chunk-index-sharing-${os.getpid()}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'nodes')
	first := 'sameprefix-first'.bytes()
	second := 'sameprefix-test2'.bytes()
	third := 'sameprefix-test3'.bytes()
	mut writer := ChunkStore.open(path) or { panic(err) }
	writer.put(second, 'second'.bytes()) or { panic(err) }
	writer.put(first, 'first'.bytes()) or { panic(err) }
	writer.close()

	mut reader := ChunkStore.open(path) or { panic(err) }
	defer { reader.close_without_checkpoint() }
	writer = ChunkStore.open(path) or { panic(err) }
	$if linux || darwin {
		assert reader.index_base.data == writer.index_base.data
	}
	writer.put(first, 'duplicate'.bytes()) or { panic(err) }
	writer.put(third, 'third'.bytes()) or { panic(err) }
	assert reader.checkpoint_info().index_entries == 2
	assert writer.checkpoint_info().index_entries == 4
	assert !reader.has(third)
	assert writer.get(first) or { panic(err) } == 'first'.bytes()
	writer.close()
	mut reopened := ChunkStore.open(path) or { panic(err) }
	assert reopened.get(third) or { panic(err) } == 'third'.bytes()
	assert reopened.get(second) or { panic(err) } == 'second'.bytes()
	assert reopened.get(first) or { panic(err) } == 'first'.bytes()
	reopened.close_without_checkpoint()

	// Even an in-place change to a same-sized snapshot must miss the cache.
	index_path := chunk_store_index_path(path)
	mut corrupt := os.read_bytes(index_path) or { panic(err) }
	corrupt[24] ^= u8(1)
	os.write_bytes(index_path, corrupt) or { panic(err) }
	reopened = ChunkStore.open(path) or { panic(err) }
	assert reopened.index_dirty
	assert reopened.get(third) or { panic(err) } == 'third'.bytes()
	reopened.close()
}

fn test_chunk_store_delta_index_append_cache_and_recovery() {
	root := os.join_path(os.vtmp_dir(), 'polly-chunk-delta-${os.getpid()}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'nodes')

	mut writer := ChunkStore.open(path) or { panic(err) }
	for i in 0 .. 10 {
		writer.put('base-${i:04d}-chunk'.bytes(), 'v-base-${i}'.bytes()) or { panic(err) }
	}
	writer.close()

	base_idx_path := chunk_store_index_path(path)
	delta_path := chunk_store_delta_path(path)
	assert os.exists(base_idx_path)
	assert !os.exists(delta_path)
	base_size_before := os.file_size(base_idx_path)

	// Appending new records uses the delta file without rewriting the base .idx.
	mut first_reader := ChunkStore.open(path) or { panic(err) }
	base_ptr := first_reader.index_base.data
	first_reader.close_without_checkpoint()

	mut appender := ChunkStore.open(path) or { panic(err) }
	for i in 0 .. 6 {
		appender.put('delta-${i:04d}-chunk'.bytes(), 'v-delta-${i}'.bytes()) or { panic(err) }
	}
	appender.checkpoint() or { panic(err) }
	assert os.file_size(base_idx_path) == base_size_before
	assert os.exists(delta_path)
	assert os.file_size(delta_path) > 0
	appender.close_without_checkpoint()

	status := ChunkStore.recovery_status(path) or { panic(err) }
	assert status.index_snapshot_valid
	assert status.index_entries == 16

	mut reader := ChunkStore.open(path) or { panic(err) }
	$if linux || darwin {
		assert reader.index_base.data == base_ptr
	}
	assert !reader.index_dirty
	assert reader.get('base-0005-chunk'.bytes()) or { panic(err) } == 'v-base-5'.bytes()
	assert reader.get('delta-0004-chunk'.bytes()) or { panic(err) } == 'v-delta-4'.bytes()
	reader.close_without_checkpoint()

	// Corrupting the delta file triggers safe recovery and full rebuild.
	mut bad_delta := os.read_bytes(delta_path) or { panic(err) }
	bad_delta[bad_delta.len - 1] ^= u8(0xff)
	os.write_bytes(delta_path, bad_delta) or { panic(err) }
	mut recovered := ChunkStore.open(path) or { panic(err) }
	assert recovered.index_dirty
	assert recovered.get('base-0005-chunk'.bytes()) or { panic(err) } == 'v-base-5'.bytes()
	assert recovered.get('delta-0004-chunk'.bytes()) or { panic(err) } == 'v-delta-4'.bytes()
	recovered.close()
	assert !os.exists(delta_path)
}

fn test_chunk_store_streaming_index_multi_batch_roundtrip_and_noscan() {
	root := os.join_path(os.vtmp_dir(), 'polly-chunk-stream-idx-${os.getpid()}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'nodes')

	// Write > 2 streaming batches (2048 * 2 + 417 = 4513 records) to exercise
	// multi-batch streaming CRC32, staging write, streaming read, and recovery_status.
	total := chunk_store_index_stream_batch_records * 2 + 417
	mut writer := ChunkStore.open(path) or { panic(err) }
	mut payloads := []ChunkPayload{cap: total}
	for i in 0 .. total {
		payloads << ChunkPayload{
			cid:  'stream-${i:06d}-cid'.bytes()
			data: 'val-${i}'.bytes()
		}
	}
	_ = writer.put_many_streaming(payloads) or { panic(err) }
	writer.checkpoint() or { panic(err) }
	writer.close_without_checkpoint()

	status := ChunkStore.recovery_status(path) or { panic(err) }
	assert status.index_snapshot_exists
	assert status.index_snapshot_valid
	assert status.index_entries == total

	// Force cache miss to exercise streaming decode directly from disk.
	invalidate_chunk_index_cache(path)
	mut reader := ChunkStore.open(path) or { panic(err) }
	assert !reader.index_dirty
	assert reader.index_base.len == total
	$if gcboehm_opt ? {
		assert reader.index_base.flags.has(.noscan_data)
	}
	for idx in [0, 1, chunk_store_index_stream_batch_records - 1, chunk_store_index_stream_batch_records,
		total - 1] {
		got := reader.get('stream-${idx:06d}-cid'.bytes()) or { panic(err) }
		assert got == 'val-${idx}'.bytes()
	}
	reader.close_without_checkpoint()

	// Flip a byte deep inside the 2nd streaming batch and verify CRC32 detects corruption.
	idx_path := chunk_store_index_path(path)
	mut raw := os.read_bytes(idx_path) or { panic(err) }
	flip_pos := 24 + chunk_store_index_stream_batch_records * 28 + 100
	raw[flip_pos] ^= u8(0x01)
	os.write_bytes(idx_path, raw) or { panic(err) }

	bad_status := ChunkStore.recovery_status(path) or { panic(err) }
	assert !bad_status.index_snapshot_valid

	invalidate_chunk_index_cache(path)
	mut healed := ChunkStore.open(path) or { panic(err) }
	assert healed.index_dirty
	assert healed.get('stream-000000-cid'.bytes()) or { panic(err) } == 'val-0'.bytes()
	assert healed.get('stream-${total - 1:06d}-cid'.bytes()) or { panic(err) } == 'val-${total - 1}'.bytes()
	healed.close()

	healed_status := ChunkStore.recovery_status(path) or { panic(err) }
	assert healed_status.index_snapshot_valid
	assert healed_status.index_entries == total
}

fn test_tree_feed_preserves_cut_and_hash_across_min_size() {
	data := []u8{len: 9000, init: u8(index * 37)}
	for minimum in [1, 64, 65, 512, 2048] {
		for mask in [u64(0), u64(4095), ~u64(0)] {
			cfg := ChunkConfig{ min_size: minimum, mask: mask }
			for split in [0, 63, 64, 65, 777, 2047, 8193] {
				mut slow := TreeChunkState{ hash: 123 }
				mut fast := slow
				for part in [data[..split], data[split..]] {
					mut cut := false
					for b in part {
						slow.hash = rolling_hash(slow.hash, b)
						slow.size++
						if slow.cut(cfg) {
							cut = true
							break
						}
					}
					assert fast.feed(part, cfg) == cut
					assert fast == slow
					if cut { break }
				}
			}
		}
	}
}
