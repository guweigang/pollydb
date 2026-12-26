module storage

import os
import hash.crc32
import sync
import time

pub struct ChunkStoreEntry {
pub:
	offset u64
	length int
}

pub struct ChunkPayload {
pub:
	cid  []u8
	data []u8
}

pub struct ChunkRecordMeta {
pub:
	cid    []u8
	length int
}

struct ChunkStoreIndexEntry {
	suffix u64
	entry  ChunkStoreEntry
}

// Snapshot entries are immutable. Only records appended by this open store
// need buckets for incremental updates.
struct ChunkIndexRecord {
	prefix u64
	suffix u64
	entry  ChunkStoreEntry
}

pub struct ChunkStore {
pub:
	path string
mut:
	file         os.File
	published_read_lock ?&sync.Mutex
	index                     map[u64][]ChunkStoreIndexEntry
	index_base                []ChunkIndexRecord
	index_delta               []ChunkIndexRecord
	index_base_write_offset   u64
	index_delta_write_offset  u64
	write_offset              u64
	maintain_index bool
	defer_index_build bool
	data_dirty   bool
	index_dirty  bool
	index_snapshot_sync_pending bool
	index_snapshot_payload []u8
	index_snapshot_entries int
}

pub struct ChunkStoreCheckpointInfo {
pub:
	data_path        string
	index_path       string
	write_offset     u64
	index_entries    int
	index_snapshot_exists bool
}

pub struct ChunkStoreCheckpointTimings {
pub:
	data_us  i64
	index_us i64
	total_us i64
}

pub struct ChunkStoreRecoveryStatus {
pub:
	data_path            string
	index_path           string
	write_offset         u64
	index_snapshot_exists bool
	index_snapshot_valid bool
	index_entries        int
}

pub enum CheckpointMode {
	data_only
	full
}

const chunk_store_index_magic = 'pdx1'
const chunk_store_index_version = u32(2)
const chunk_store_delta_magic = 'pdd1'
const chunk_store_delta_merge_limit = 32768
const chunk_store_index_stream_batch_records = 2048
const chunk_store_crc32_ieee = crc32.new(crc32.ieee)

pub fn ChunkStore.open(path string) !ChunkStore {
	return ChunkStore.open_with_index(path, true)
}

pub fn ChunkStore.open_high_throughput(path string) !ChunkStore {
	return ChunkStore.open_deferred_index(path)
}

pub fn ChunkStore.open_without_index(path string) !ChunkStore {
	return ChunkStore.open_with_index(path, false)
}

pub fn ChunkStore.open_deferred_index(path string) !ChunkStore {
	return ChunkStore.open_with_modes(path, true, true)
}

fn chunk_store_index_path(path string) string {
	return '${path}.idx'
}

fn chunk_store_delta_path(path string) string {
	return '${path}.idx.delta'
}

fn ChunkStore.open_with_index(path string, maintain_index bool) !ChunkStore {
	return ChunkStore.open_with_modes(path, maintain_index, false)
}

fn ChunkStore.open_with_modes(path string, maintain_index bool, defer_index_build bool) !ChunkStore {
	mut file := os.open_file(path, 'ab+', 0o666)!
	file.seek(0, .end)!
	write_offset := u64(file.tell()!)
	mut store := ChunkStore{
		path: path
		file: file
		index: map[u64][]ChunkStoreIndexEntry{}
		write_offset: write_offset
		maintain_index: maintain_index
		defer_index_build: defer_index_build
		data_dirty: false
		index_dirty: false
		index_snapshot_sync_pending: false
		index_snapshot_payload: []u8{}
		index_snapshot_entries: 0
	}
	if maintain_index && write_offset > 0 {
		if !store.load_index_snapshot()! {
			store.rebuild_index_from_file()!
		}
	}
	return store
}

pub fn (mut store ChunkStore) close() {
	store.checkpoint_internal(true, true) or {}
	store.file.close()
}

pub fn (mut store ChunkStore) close_without_checkpoint() {
	if store.data_dirty {
		store.file.flush()
	}
	store.file.close()
}

pub fn (mut store ChunkStore) checkpoint() ! {
	store.checkpoint_mode(.full)!
}

pub fn (mut store ChunkStore) refresh_index_snapshot() ! {
	if !store.maintain_index {
		return
	}
	if store.data_dirty {
		store.file.flush()
	}
	if store.index_dirty {
		store.persist_index_snapshot(true)!
		store.index_dirty = false
		store.index_snapshot_sync_pending = false
		return
	}
	if store.index_snapshot_sync_pending {
		store.sync_index_snapshot_file()!
		store.index_snapshot_sync_pending = false
	}
}

pub fn (mut store ChunkStore) checkpoint_timed() !ChunkStoreCheckpointTimings {
	return store.checkpoint_timed_mode(.full)
}

pub fn (mut store ChunkStore) checkpoint_mode(mode CheckpointMode) ! {
	match mode {
		.data_only {
			store.checkpoint_internal(false, false)!
		}
		.full {
			store.checkpoint_internal(true, true)!
		}
	}
}

pub fn (mut store ChunkStore) checkpoint_timed_mode(mode CheckpointMode) !ChunkStoreCheckpointTimings {
	return match mode {
		.data_only { store.checkpoint_timed_internal(false, false) }
		.full { store.checkpoint_timed_internal(true, true) }
	}
}

fn (mut store ChunkStore) checkpoint_internal(persist_snapshot bool, sync_snapshot bool) ! {
	if store.data_dirty {
		store.file.flush()
		$if darwin || linux || windows {
			chunk_store_fsync_fd(store.file.fd)!
		}
		store.data_dirty = false
	}
	if persist_snapshot && store.maintain_index && store.index_dirty {
		store.persist_index_snapshot(sync_snapshot)!
		store.index_dirty = false
		store.index_snapshot_sync_pending = !sync_snapshot
	} else if persist_snapshot && sync_snapshot && store.index_snapshot_sync_pending {
		store.sync_index_snapshot_file()!
		store.index_snapshot_sync_pending = false
	}
}

fn (mut store ChunkStore) checkpoint_timed_internal(persist_snapshot bool, sync_snapshot bool) !ChunkStoreCheckpointTimings {
	mut total_sw := time.new_stopwatch()
	mut data_us := i64(0)
	mut index_us := i64(0)
	if store.data_dirty {
		mut sw := time.new_stopwatch()
		store.file.flush()
		$if darwin || linux || windows {
			chunk_store_fsync_fd(store.file.fd)!
		}
		store.data_dirty = false
		data_us = sw.elapsed().microseconds()
	}
	if persist_snapshot && store.maintain_index && store.index_dirty {
		mut sw := time.new_stopwatch()
		store.persist_index_snapshot(sync_snapshot)!
		store.index_dirty = false
		store.index_snapshot_sync_pending = !sync_snapshot
		index_us = sw.elapsed().microseconds()
	} else if persist_snapshot && sync_snapshot && store.index_snapshot_sync_pending {
		mut sw := time.new_stopwatch()
		store.sync_index_snapshot_file()!
		store.index_snapshot_sync_pending = false
		index_us = sw.elapsed().microseconds()
	}
	return ChunkStoreCheckpointTimings{
		data_us: data_us
		index_us: index_us
		total_us: total_sw.elapsed().microseconds()
	}
}

pub fn (store ChunkStore) checkpoint_info() ChunkStoreCheckpointInfo {
	index_path := chunk_store_index_path(store.path)
	return ChunkStoreCheckpointInfo{
		data_path: store.path
		index_path: index_path
		write_offset: store.write_offset
		index_entries: store.index_base.len + store.index_delta.len + store.index_snapshot_entries
		index_snapshot_exists: os.exists(index_path)
	}
}

pub fn ChunkStore.recovery_status(path string) !ChunkStoreRecoveryStatus {
	index_path := chunk_store_index_path(path)
	if !os.exists(path) {
		return ChunkStoreRecoveryStatus{
			data_path: path
			index_path: index_path
			write_offset: 0
			index_snapshot_exists: os.exists(index_path)
			index_snapshot_valid: false
			index_entries: 0
		}
	}
	write_offset := u64(os.file_size(path))
	mut status := ChunkStoreRecoveryStatus{
		data_path: path
		index_path: index_path
		write_offset: write_offset
		index_snapshot_exists: os.exists(index_path)
		index_snapshot_valid: false
		index_entries: 0
	}
	if !status.index_snapshot_exists {
		return status
	}
	index_size := os.file_size(index_path)
	if index_size < 24 || (index_size - 24) % 28 != 0 {
		return status
	}
	mut idx_file := os.open(index_path) or { return status }
	defer {
		idx_file.close()
	}
	mut header := []u8{len: 24}
	if (idx_file.read_bytes_into(0, mut header) or { return status }) != 24 {
		return status
	}
	if header[..4].bytestr() != chunk_store_index_magic {
		return status
	}
	version := chunk_store_read_u32_le(header[4..8])
	if version != chunk_store_index_version {
		return status
	}
	snapshot_offset := chunk_store_read_u64_le(header, 8)
	if snapshot_offset > write_offset {
		return status
	}
	expected_checksum := chunk_store_read_u32_le(header[16..20])
	entry_count := int(chunk_store_read_u32_le(header[20..24]))
	if entry_count < 0 || u64(entry_count) != (index_size - 24) / 28 {
		return status
	}
	mut crc := chunk_store_crc32_ieee.update(0, header[20..24])
	mut buf := []u8{len: chunk_store_index_stream_batch_records * 28}
	defer {
		unsafe { buf.free() }
	}
	mut file_offset := u64(24)
	for file_offset < index_size {
		remaining := int(if index_size - file_offset > u64(buf.len) {
			u64(buf.len)
		} else {
			index_size - file_offset
		})
		mut slice := unsafe { buf[..remaining] }
		n := idx_file.read_bytes_into(file_offset, mut slice) or { return status }
		if n != remaining {
			return status
		}
		crc = chunk_store_crc32_ieee.update(crc, slice)
		file_offset += u64(n)
	}
	if crc != expected_checksum {
		return status
	}
	mut total_entries := entry_count
	if snapshot_offset < write_offset {
		delta_path := chunk_store_delta_path(path)
		if !os.exists(delta_path) {
			return status
		}
		delta_data := os.read_bytes(delta_path) or { return status }
		delta_records, end_offset, ok := decode_chunk_index_delta_frames(delta_data, snapshot_offset)
		if !ok || end_offset != write_offset {
			return status
		}
		total_entries += delta_records.len
	}
	return ChunkStoreRecoveryStatus{
		data_path: status.data_path
		index_path: status.index_path
		write_offset: status.write_offset
		index_snapshot_exists: status.index_snapshot_exists
		index_snapshot_valid: true
		index_entries: total_entries
	}
}

pub fn (store ChunkStore) should_defer_index_build() bool {
	return store.maintain_index && store.defer_index_build
}

// Visit native payloads without loading or modifying the local index.
fn visit_chunk_store_payloads(path string, visit fn (ChunkPayload) !) ! {
	mut file := os.open(path)!
	defer { file.close() }
	size := os.file_size(path)
	mut offset := u64(0)
	for offset < size {
		header := file.read_bytes_at(8, offset)
		if header.len != 8 {
			return error('truncated chunk header in ${path}')
		}
		cid_len := int(chunk_store_read_u32_le(header[..4]))
		data_len := int(chunk_store_read_u32_le(header[4..]))
		offset += 8
		if cid_len <= 0 || data_len < 0 || data_len > max_int - cid_len
			|| u64(cid_len + data_len) > size - offset {
			return error('invalid chunk record in ${path} at offset ${offset - 8}')
		}
		record := file.read_bytes_at(cid_len + data_len, offset)
		if record.len != cid_len + data_len {
			return error('truncated chunk record in ${path}')
		}
		visit(ChunkPayload{cid: record[..cid_len], data: record[cid_len..]})!
		offset += u64(record.len)
	}
}

pub fn (store ChunkStore) has(cid []u8) bool {
	if !store.maintain_index {
		return false
	}
	_ := store.index_lookup(cid) or { return false }
	return true
}

pub fn (mut store ChunkStore) put(cid []u8, data []u8) !ChunkStoreEntry {
	offset := store.write_offset
	mut header := []u8{cap: 8}
	chunk_store_append_header(mut header, cid.len, data.len)
	_ = storage_file_write(mut store.file, header)!
	_ = storage_file_write(mut store.file, cid)!
	_ = storage_file_write(mut store.file, data)!
	store.write_offset += u64(header.len + cid.len + data.len)
	store.data_dirty = true
	entry := ChunkStoreEntry{
		offset: offset
		length: data.len
	}
	if store.maintain_index {
		store.index_add(cid, entry)
		store.index_dirty = true
	}
	return entry
}

pub fn (mut store ChunkStore) put_many(payloads []ChunkPayload) ![]ChunkStoreEntry {
	if payloads.len == 0 {
		return []ChunkStoreEntry{}
	}
	mut entries := []ChunkStoreEntry{cap: payloads.len}
	mut total_len := 0
	for payload in payloads {
		total_len += 8 + payload.cid.len + payload.data.len
	}
	mut buf := []u8{cap: total_len}
	mut offset := store.write_offset
	for payload in payloads {
		chunk_store_append_header(mut buf, payload.cid.len, payload.data.len)
		buf << payload.cid
		buf << payload.data
		entry := ChunkStoreEntry{
			offset: offset
			length: payload.data.len
		}
		entries << entry
		if store.maintain_index {
			store.index_add(payload.cid, entry)
		}
		offset += u64(8 + payload.cid.len + payload.data.len)
	}
	_ = storage_file_write(mut store.file, buf)!
	store.write_offset = offset
	store.data_dirty = true
	if store.maintain_index {
		store.index_dirty = true
	}
	return entries
}

pub fn (mut store ChunkStore) put_many_streaming(payloads []ChunkPayload) ![]ChunkStoreEntry {
	if payloads.len == 0 {
		return []ChunkStoreEntry{}
	}
	mut entries := []ChunkStoreEntry{cap: payloads.len}
	mut header := []u8{cap: 8}
	mut offset := store.write_offset
	for payload in payloads {
		header.clear()
		chunk_store_append_header(mut header, payload.cid.len, payload.data.len)
		_ = storage_file_write(mut store.file, header)!
		_ = storage_file_write(mut store.file, payload.cid)!
		_ = storage_file_write(mut store.file, payload.data)!
		entry := ChunkStoreEntry{
			offset: offset
			length: payload.data.len
		}
		entries << entry
		if store.maintain_index {
			store.index_add(payload.cid, entry)
		}
		offset += u64(8 + payload.cid.len + payload.data.len)
	}
	store.write_offset = offset
	store.data_dirty = true
	if store.maintain_index {
		store.index_dirty = true
	}
	return entries
}

pub fn (mut store ChunkStore) put_encoded_batch(records []u8, metas []ChunkRecordMeta) ![]ChunkStoreEntry {
	if metas.len == 0 {
		return []ChunkStoreEntry{}
	}
	mut entries := []ChunkStoreEntry{cap: metas.len}
	mut offset := store.write_offset
	for meta in metas {
		entry := ChunkStoreEntry{
			offset: offset
			length: meta.length
		}
		entries << entry
		if store.maintain_index {
			store.index_add(meta.cid, entry)
		}
		offset += u64(8 + meta.cid.len + meta.length)
	}
	_ = storage_file_write(mut store.file, records)!
	store.write_offset = offset
	store.data_dirty = true
	if store.maintain_index {
		store.index_dirty = true
	}
	return entries
}

fn (mut store ChunkStore) put_chunk_cids_scatter(data []u8, chunk_cids []ChunkCid) ![]ChunkStoreEntry {
	return store.put_chunk_cids_writev(data, chunk_cids)
}

pub fn (mut store ChunkStore) get(cid []u8) ![]u8 {
	if !store.maintain_index {
		return error('chunk store index disabled')
	}
	entry := store.index_get(cid) or {
		if store.published_read_lock != none {
			return error('chunk not found: ${cid.hex()}')
		}
		store.rebuild_index_from_file()!
		store.index_get(cid) or {
			return error('chunk not found: ${cid.hex()}')
		}
	}
	if store.data_dirty {
		store.file.flush()
	}
	mut record := []u8{len: 8 + cid.len + entry.length}
	if file_mutex := store.published_read_lock {
		mut read_lock := file_mutex
		// os.File.read_bytes_into seeks on the FILE stream before reading.
		read_lock.@lock()
		defer { read_lock.unlock() }
		_ = store.file.read_bytes_into(entry.offset, mut record)!
	} else {
		_ = store.file.read_bytes_into(entry.offset, mut record)!
	}
	cid_len := int(chunk_store_read_u32_le_at(record, 0))
	data_len := int(chunk_store_read_u32_le_at(record, 4))
	if cid_len != cid.len || data_len != entry.length {
		return error('chunk header mismatch at offset ${entry.offset}')
	}
	cid_buf := unsafe { record[8..8 + cid_len] }
	if cid_buf != cid {
		return error('chunk cid mismatch at offset ${entry.offset}')
	}
	header_len := 8 + cid_len
	if data_len == 0 {
		return []u8{}
	}
	unsafe {
		vmemmove(record.data, &u8(record.data) + header_len, data_len)
	}
	record.trim(data_len)
	return record
}

pub fn (mut store ChunkStore) finalize_deferred_index_build() ! {
	if !store.should_defer_index_build() {
		return
	}
	if store.index_base.len > 0 || store.index.len > 0 {
		return
	}
	store.rebuild_index_from_file()!
}

fn decode_chunk_index_records_from_payload(payload []u8) []ChunkIndexRecord {
	if payload.len == 0 || payload.len % 28 != 0 {
		return []ChunkIndexRecord{}
	}
	count := payload.len / 28
	mut records := []ChunkIndexRecord{cap: count}
	for pos := 0; pos < payload.len; pos += 28 {
		records << ChunkIndexRecord{
			prefix: chunk_store_read_u64_le(payload, pos)
			suffix: chunk_store_read_u64_le(payload, pos + 8)
			entry:  ChunkStoreEntry{
				offset: chunk_store_read_u64_le(payload, pos + 16)
				length: int(chunk_store_read_u32_le_at(payload, pos + 24))
			}
		}
	}
	return records
}

fn chunk_index_records_sorted(records []ChunkIndexRecord) bool {
	for i := 1; i < records.len; i++ {
		if compare_chunk_index_records(&records[i - 1], &records[i]) > 0 {
			return false
		}
	}
	return true
}

fn merge_sorted_chunk_index_records(left []ChunkIndexRecord, right []ChunkIndexRecord) []ChunkIndexRecord {
	if left.len == 0 {
		return right
	}
	if right.len == 0 {
		return left
	}
	mut out := []ChunkIndexRecord{cap: left.len + right.len}
	mut i := 0
	mut j := 0
	for i < left.len && j < right.len {
		if compare_chunk_index_records(&left[i], &right[j]) <= 0 {
			out << left[i]
			i++
		} else {
			out << right[j]
			j++
		}
	}
	for i < left.len {
		out << left[i]
		i++
	}
	for j < right.len {
		out << right[j]
		j++
	}
	return out
}

fn encode_chunk_index_delta_frame(prev_offset u64, next_offset u64, entry_count int, payload []u8) []u8 {
	mut frame := []u8{cap: 28 + payload.len}
	frame << chunk_store_delta_magic.bytes()
	chunk_store_append_u64_le(mut frame, prev_offset)
	chunk_store_append_u64_le(mut frame, next_offset)
	chunk_store_append_u32_le(mut frame, u32(entry_count))
	chunk_store_append_u32_le(mut frame, 0)
	frame << payload
	// Checksum covers prev_offset, next_offset, entry_count, and payload without copying.
	mut crc := chunk_store_crc32_ieee.update(0, frame[4..24])
	if payload.len > 0 {
		crc = chunk_store_crc32_ieee.update(crc, payload)
	}
	chunk_store_write_u32_le(mut frame, 24, crc)
	return frame
}

fn decode_chunk_index_delta_frames(data []u8, start_offset u64) ([]ChunkIndexRecord, u64, bool) {
	mut records := []ChunkIndexRecord{}
	mut cursor := 0
	mut cur_offset := start_offset
	for cursor < data.len {
		if data.len - cursor < 28 {
			return []ChunkIndexRecord{}, cur_offset, false
		}
		if data[cursor..cursor + 4].bytestr() != chunk_store_delta_magic {
			return []ChunkIndexRecord{}, cur_offset, false
		}
		prev_offset := chunk_store_read_u64_le(data, cursor + 4)
		next_offset := chunk_store_read_u64_le(data, cursor + 12)
		entry_count := int(chunk_store_read_u32_le_at(data, cursor + 20))
		expected_crc := chunk_store_read_u32_le_at(data, cursor + 24)
		if prev_offset != cur_offset || next_offset < prev_offset || entry_count < 0 {
			return []ChunkIndexRecord{}, cur_offset, false
		}
		payload_bytes := entry_count * 28
		payload_start := cursor + 28
		payload_end := payload_start + payload_bytes
		if payload_end > data.len {
			return []ChunkIndexRecord{}, cur_offset, false
		}
		mut crc := chunk_store_crc32_ieee.update(0, data[cursor + 4..cursor + 24])
		if payload_bytes > 0 {
			crc = chunk_store_crc32_ieee.update(crc, data[payload_start..payload_end])
		}
		if crc != expected_crc {
			return []ChunkIndexRecord{}, cur_offset, false
		}
		if payload_bytes > 0 {
			records << decode_chunk_index_records_from_payload(data[payload_start..payload_end])
		}
		cur_offset = next_offset
		cursor = payload_end
	}
	if !chunk_index_records_sorted(records) {
		records.sort_with_compare(compare_chunk_index_records)
	}
	return records, cur_offset, true
}

fn encode_chunk_index_records_batch(records []ChunkIndexRecord, start int, end int, mut buf []u8) {
	buf.clear()
	for i in start .. end {
		record := records[i]
		chunk_store_append_u64_le(mut buf, record.prefix)
		chunk_store_append_u64_le(mut buf, record.suffix)
		chunk_store_append_u64_le(mut buf, record.entry.offset)
		chunk_store_append_u32_le(mut buf, u32(record.entry.length))
	}
}

// write_chunk_index_snapshot_streaming writes a pdx1 baseline index using a
// fixed ~56 KiB staging buffer and streaming CRC32 instead of allocating a
// contiguous multi-megabyte buffer in the GC heap.
fn write_chunk_index_snapshot_streaming(tmp_path string, write_offset u64, records []ChunkIndexRecord) ! {
	mkdir_storage_path(os.dir(tmp_path))!
	mut buf := []u8{cap: chunk_store_index_stream_batch_records * 28}
	defer {
		unsafe { buf.free() }
	}

	// Pass 1: streaming CRC32 over entry_count + encoded records.
	mut count_bytes := []u8{cap: 4}
	chunk_store_append_u32_le(mut count_bytes, u32(records.len))
	mut crc := chunk_store_crc32_ieee.update(0, count_bytes)
	for start := 0; start < records.len; start += chunk_store_index_stream_batch_records {
		end := if start + chunk_store_index_stream_batch_records < records.len {
			start + chunk_store_index_stream_batch_records
		} else {
			records.len
		}
		encode_chunk_index_records_batch(records, start, end, mut buf)
		crc = chunk_store_crc32_ieee.update(crc, buf)
	}

	mut header := []u8{cap: 24}
	header << chunk_store_index_magic.bytes()
	chunk_store_append_u32_le(mut header, chunk_store_index_version)
	chunk_store_append_u64_le(mut header, write_offset)
	chunk_store_append_u32_le(mut header, crc)
	chunk_store_append_u32_le(mut header, u32(records.len))

	// Pass 2: stream header + batches to the staging file and fsync.
	$if windows {
		mut writer := WindowsAtomicStageWriter.open(tmp_path)!
		defer {
			writer.close_quiet()
		}
		writer.write_all(header)!
		for start := 0; start < records.len; start += chunk_store_index_stream_batch_records {
			end := if start + chunk_store_index_stream_batch_records < records.len {
				start + chunk_store_index_stream_batch_records
			} else {
				records.len
			}
			encode_chunk_index_records_batch(records, start, end, mut buf)
			writer.write_all(buf)!
		}
		writer.flush_and_close()!
	} $else {
		mut tmp_file := os.open_file(tmp_path, 'wb', 0o666)!
		defer {
			tmp_file.close()
		}
		written_hdr := tmp_file.write(header)!
		if written_hdr != header.len {
			return error('short index header write: wrote ${written_hdr} of ${header.len} bytes')
		}
		for start := 0; start < records.len; start += chunk_store_index_stream_batch_records {
			end := if start + chunk_store_index_stream_batch_records < records.len {
				start + chunk_store_index_stream_batch_records
			} else {
				records.len
			}
			encode_chunk_index_records_batch(records, start, end, mut buf)
			written := tmp_file.write(buf)!
			if written != buf.len {
				return error('short index batch write: wrote ${written} of ${buf.len} bytes')
			}
		}
		tmp_file.flush()
		$if darwin || linux {
			chunk_store_fsync_fd(tmp_file.fd)!
		}
	}
}

fn (mut store ChunkStore) persist_index_snapshot(sync_snapshot bool) ! {
	if store.path.len == 0 {
		return
	}
	index_path := chunk_store_index_path(store.path)
	delta_path := chunk_store_delta_path(store.path)
	can_append_delta := store.index_base.len > 0
		&& store.index_base_write_offset > 0
		&& store.index_delta_write_offset <= store.write_offset
		&& store.index_snapshot_entries > 0
		&& store.index_delta.len + store.index_snapshot_entries <= chunk_store_delta_merge_limit
		&& os.exists(index_path)
	if can_append_delta {
		prev_offset := if store.index_delta_write_offset > 0 {
			store.index_delta_write_offset
		} else {
			store.index_base_write_offset
		}
		frame := encode_chunk_index_delta_frame(prev_offset, store.write_offset,
			store.index_snapshot_entries, store.index_snapshot_payload)
		mut delta_file := os.open_file(delta_path, 'ab', 0o666)!
		defer {
			delta_file.close()
		}
		_ = storage_file_write(mut delta_file, frame)!
		delta_file.flush()
		if sync_snapshot {
			$if darwin || linux || windows {
				chunk_store_fsync_fd(delta_file.fd)!
			}
		}
		mut added := decode_chunk_index_records_from_payload(store.index_snapshot_payload)
		if !chunk_index_records_sorted(added) {
			added.sort_with_compare(compare_chunk_index_records)
		}
		merged_delta := merge_sorted_chunk_index_records(store.index_delta, added)
		if added.len > 0 && merged_delta.data != added.data {
			unsafe { added.free() }
		}
		store.index_delta = merged_delta
		store.index_delta_write_offset = store.write_offset
		store.index = map[u64][]ChunkStoreIndexEntry{}
		store.index_snapshot_payload = []u8{}
		store.index_snapshot_entries = 0
		store.publish_index_cache_after_persist(index_path, delta_path, true)
		return
	}

	mut added := decode_chunk_index_records_from_payload(store.index_snapshot_payload)
	if !chunk_index_records_sorted(added) {
		added.sort_with_compare(compare_chunk_index_records)
	}
	mut merged_delta := merge_sorted_chunk_index_records(store.index_delta, added)
	merged_base := merge_sorted_chunk_index_records(store.index_base, merged_delta)
	if added.len > 0 && added.data != merged_delta.data && added.data != merged_base.data {
		unsafe { added.free() }
	}
	if merged_delta.len > 0 && merged_delta.data != store.index_delta.data
		&& merged_delta.data != merged_base.data {
		unsafe { merged_delta.free() }
	}
	tmp_path := atomic_stage_path(index_path)
	write_chunk_index_snapshot_streaming(tmp_path, store.write_offset, merged_base) or {
		os.rm(tmp_path) or {}
		return err
	}
	atomic_replace_file(tmp_path, index_path) or {
		os.rm(tmp_path) or {}
		return err
	}
	if os.exists(delta_path) {
		os.rm(delta_path) or {}
	}
	store.index_base = merged_base
	store.index_delta = []ChunkIndexRecord{}
	store.index_base_write_offset = store.write_offset
	store.index_delta_write_offset = store.write_offset
	store.index = map[u64][]ChunkStoreIndexEntry{}
	store.index_snapshot_payload = []u8{}
	store.index_snapshot_entries = 0
	store.publish_index_cache_after_persist(index_path, delta_path, false)
}

fn (store ChunkStore) sync_index_snapshot_file() ! {
	delta_path := chunk_store_delta_path(store.path)
	target := if os.exists(delta_path) { delta_path } else { chunk_store_index_path(store.path) }
	mut index_file := os.open_file(target, 'rb', 0o666)!
	defer {
		index_file.close()
	}
	index_file.flush()
	$if darwin || linux || windows {
		chunk_store_fsync_fd(index_file.fd)!
	}
}

// Decode the existing sidecar format directly from an open file using a fixed
// ~56 KiB read buffer so large `.idx` snapshots never allocate a second
// multi-megabyte byte buffer on cache miss or cold restart.
fn (mut store ChunkStore) decode_index_snapshot_streaming(mut file os.File, file_size u64, delta_data []u8) bool {
	if file_size < 24 || (file_size - 24) % 28 != 0 {
		return false
	}
	mut header := []u8{len: 24}
	if (file.read_bytes_into(0, mut header) or { return false }) != 24 {
		return false
	}
	if header[..4].bytestr() != chunk_store_index_magic {
		return false
	}
	version := chunk_store_read_u32_le(header[4..8])
	if version != chunk_store_index_version {
		return false
	}
	snapshot_offset := chunk_store_read_u64_le(header, 8)
	if snapshot_offset > store.write_offset {
		return false
	}
	expected_checksum := chunk_store_read_u32_le(header[16..20])
	entry_count := int(chunk_store_read_u32_le(header[20..24]))
	if entry_count < 0 || u64(entry_count) != (file_size - 24) / 28 {
		return false
	}
	mut delta_records := []ChunkIndexRecord{}
	mut end_offset := snapshot_offset
	if snapshot_offset < store.write_offset {
		if delta_data.len == 0 {
			return false
		}
		decoded_delta, delta_end, ok := decode_chunk_index_delta_frames(delta_data, snapshot_offset)
		if !ok || delta_end != store.write_offset {
			return false
		}
		delta_records = decoded_delta.clone()
		end_offset = delta_end
	}
	mut records := []ChunkIndexRecord{len: entry_count}
	mut crc := chunk_store_crc32_ieee.update(0, header[20..24])
	mut buf := []u8{len: chunk_store_index_stream_batch_records * 28}
	defer {
		unsafe { buf.free() }
	}
	mut file_offset := u64(24)
	mut out_idx := 0
	mut is_sorted := true
	for file_offset < file_size {
		remaining := int(if file_size - file_offset > u64(buf.len) {
			u64(buf.len)
		} else {
			file_size - file_offset
		})
		mut slice := unsafe { buf[..remaining] }
		n := file.read_bytes_into(file_offset, mut slice) or { return false }
		if n != remaining {
			return false
		}
		crc = chunk_store_crc32_ieee.update(crc, slice)
		for pos := 0; pos < n; pos += 28 {
			rec := ChunkIndexRecord{
				prefix: chunk_store_read_u64_le(slice, pos)
				suffix: chunk_store_read_u64_le(slice, pos + 8)
				entry:  ChunkStoreEntry{
					offset: chunk_store_read_u64_le(slice, pos + 16)
					length: int(chunk_store_read_u32_le_at(slice, pos + 24))
				}
			}
			if is_sorted && out_idx > 0 {
				prev := records[out_idx - 1]
				if prev.prefix > rec.prefix || (prev.prefix == rec.prefix && prev.suffix > rec.suffix) {
					is_sorted = false
				}
			}
			records[out_idx] = rec
			out_idx++
		}
		file_offset += u64(n)
	}
	if crc != expected_checksum || out_idx != entry_count {
		unsafe { records.free() }
		return false
	}
	if !is_sorted {
		records.sort_with_compare(compare_chunk_index_records)
	}
	store.index_base = records
	store.index_delta = delta_records
	store.index_base_write_offset = snapshot_offset
	store.index_delta_write_offset = end_offset
	return true
}

fn (mut store ChunkStore) index_add(cid []u8, entry ChunkStoreEntry) {
	prefix, suffix := chunk_store_index_parts(cid)
	store.index_add_parts(prefix, suffix, entry)
}

fn (mut store ChunkStore) index_add_parts(prefix u64, suffix u64, entry ChunkStoreEntry) {
	mut bucket := store.index[prefix] or { []ChunkStoreIndexEntry{} }
	bucket << ChunkStoreIndexEntry{
		suffix: suffix
		entry: entry
	}
	store.index[prefix] = bucket
	if store.maintain_index {
		chunk_store_append_u64_le(mut store.index_snapshot_payload, prefix)
		chunk_store_append_u64_le(mut store.index_snapshot_payload, suffix)
		chunk_store_append_u64_le(mut store.index_snapshot_payload, entry.offset)
		chunk_store_append_u32_le(mut store.index_snapshot_payload, u32(entry.length))
		store.index_snapshot_entries++
	}
}

fn (mut store ChunkStore) rebuild_index_from_entries(chunk_cids []ChunkCid, entries []ChunkStoreEntry) {
	if !store.maintain_index || chunk_cids.len == 0 || chunk_cids.len != entries.len {
		return
	}
	for idx, chunk_cid in chunk_cids {
		store.index_add(chunk_cid.cid, entries[idx])
	}
}

fn (mut store ChunkStore) rebuild_index_from_file() ! {
	if store.write_offset == 0 {
		return
	}
	store.index = map[u64][]ChunkStoreIndexEntry{}
	store.index_base = []ChunkIndexRecord{}
	store.index_delta = []ChunkIndexRecord{}
	store.index_base_write_offset = 0
	store.index_delta_write_offset = 0
	store.index_snapshot_payload = []u8{}
	store.index_snapshot_entries = 0
	$if darwin || linux {
		store.rebuild_index_from_mmap()!
	} $else {
		store.rebuild_index_from_file_reads()!
	}
	// A rebuilt in-memory index means the on-disk snapshot is stale or missing.
	store.index_dirty = true
	store.index_snapshot_sync_pending = false
}

fn (mut store ChunkStore) rebuild_index_from_file_reads() ! {
	mut offset := u64(0)
	mut header := []u8{len: 8}
	for offset < store.write_offset {
		_ = store.file.read_bytes_into(offset, mut header)!
		cid_len := int(chunk_store_read_u32_le(header[..4]))
		data_len := int(chunk_store_read_u32_le(header[4..8]))
		if cid_len <= 0 || data_len < 0 {
			return error('invalid chunk record at offset ${offset}')
		}
		mut cid := []u8{len: cid_len}
		_ = store.file.read_bytes_into(offset + 8, mut cid)!
		entry := ChunkStoreEntry{
			offset: offset
			length: data_len
		}
		store.index_add(cid, entry)
		offset += u64(8 + cid_len + data_len)
	}
}

fn compare_chunk_index_records(left &ChunkIndexRecord, right &ChunkIndexRecord) int {
	if left.prefix != right.prefix {
		return if left.prefix < right.prefix { -1 } else { 1 }
	}
	if left.suffix != right.suffix {
		return if left.suffix < right.suffix { -1 } else { 1 }
	}
	// Keep the first physical record on duplicate writes, as the buckets do.
	if left.entry.offset != right.entry.offset {
		return if left.entry.offset < right.entry.offset { -1 } else { 1 }
	}
	return 0
}

fn (store ChunkStore) index_get(cid []u8) !ChunkStoreEntry {
	return store.index_lookup(cid) or { return error('chunk not found') }
}

fn lookup_sorted_chunk_index_records(records []ChunkIndexRecord, prefix u64, suffix u64) ?ChunkStoreEntry {
	mut low := 0
	mut high := records.len
	for low < high {
		middle := low + (high - low) / 2
		record := records[middle]
		if record.prefix < prefix || (record.prefix == prefix && record.suffix < suffix) {
			low = middle + 1
		} else {
			high = middle
		}
	}
	if low < records.len {
		record := records[low]
		if record.prefix == prefix && record.suffix == suffix {
			return record.entry
		}
	}
	return none
}

fn (store ChunkStore) index_lookup(cid []u8) ?ChunkStoreEntry {
	prefix, suffix := chunk_store_index_parts(cid)
	if entry := lookup_sorted_chunk_index_records(store.index_base, prefix, suffix) {
		return entry
	}
	if store.index_delta.len > 0 {
		if entry := lookup_sorted_chunk_index_records(store.index_delta, prefix, suffix) {
			return entry
		}
	}
	if bucket := store.index[prefix] {
		for item in bucket {
			if item.suffix == suffix {
				return item.entry
			}
		}
	}
	return none
}

fn chunk_store_record_header(cid_len int, data_len int) []u8 {
	mut out := []u8{cap: 8}
	chunk_store_append_header(mut out, cid_len, data_len)
	return out
}

fn chunk_store_append_header(mut out []u8, cid_len int, data_len int) {
	out << [
		u8(cid_len & 0xff),
		u8((cid_len >> 8) & 0xff),
		u8((cid_len >> 16) & 0xff),
		u8((cid_len >> 24) & 0xff),
		u8(data_len & 0xff),
		u8((data_len >> 8) & 0xff),
		u8((data_len >> 16) & 0xff),
		u8((data_len >> 24) & 0xff),
	]
}

fn chunk_store_append_record(mut out []u8, cid []u8, data []u8) {
	chunk_store_append_header(mut out, cid.len, data.len)
	out << cid
	out << data
}

fn chunk_store_fill_header(mut out [8]u8, cid_len int, data_len int) {
	out[0] = u8(cid_len & 0xff)
	out[1] = u8((cid_len >> 8) & 0xff)
	out[2] = u8((cid_len >> 16) & 0xff)
	out[3] = u8((cid_len >> 24) & 0xff)
	out[4] = u8(data_len & 0xff)
	out[5] = u8((data_len >> 8) & 0xff)
	out[6] = u8((data_len >> 16) & 0xff)
	out[7] = u8((data_len >> 24) & 0xff)
}

fn chunk_store_read_u32_le(data []u8) u32 {
	return u32(data[0]) | (u32(data[1]) << 8) | (u32(data[2]) << 16) | (u32(data[3]) << 24)
}

fn chunk_store_read_u32_le_at(data []u8, offset int) u32 {
	return u32(data[offset]) | (u32(data[offset + 1]) << 8) | (u32(data[offset + 2]) << 16) | (u32(data[offset + 3]) << 24)
}

fn chunk_store_append_u32_le(mut out []u8, value u32) {
	out << u8(value & 0xff)
	out << u8((value >> 8) & 0xff)
	out << u8((value >> 16) & 0xff)
	out << u8((value >> 24) & 0xff)
}

fn chunk_store_write_u32_le(mut out []u8, offset int, value u32) {
	out[offset + 0] = u8(value & 0xff)
	out[offset + 1] = u8((value >> 8) & 0xff)
	out[offset + 2] = u8((value >> 16) & 0xff)
	out[offset + 3] = u8((value >> 24) & 0xff)
}

fn chunk_store_append_u64_le(mut out []u8, value u64) {
	for shift in [0, 8, 16, 24, 32, 40, 48, 56] {
		out << u8((value >> shift) & 0xff)
	}
}

fn chunk_store_read_u64_le(data []u8, start int) u64 {
	mut value := u64(0)
	for idx in 0 .. 8 {
		value |= u64(data[start + idx]) << (idx * 8)
	}
	return value
}

fn chunk_store_index_parts(cid []u8) (u64, u64) {
	return chunk_store_read_u64_be(cid, 0), chunk_store_read_u64_be(cid, 8)
}

fn chunk_store_read_u64_be(data []u8, start int) u64 {
	mut value := u64(0)
	for idx in 0 .. 8 {
		pos := start + idx
		byte := if pos < data.len { data[pos] } else { u8(0) }
		value = (value << 8) | u64(byte)
	}
	return value
}
