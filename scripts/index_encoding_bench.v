module main

import os
import storage
import time

fn main() {
	benchmark() or { panic(err) }
}

fn benchmark() ! {
	dir := os.join_path(os.vtmp_dir(), 'index-encoding-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := storage.PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	table := storage.TableDef.new('events', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('label', .string_, false)!,
		storage.ColumnDef.new('seq', .i64_, false)!,
	], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [
		storage.SchemaIndexDef.covering('labels', 'label')!,
		storage.SchemaIndexDef.new('numbers', 'seq')!,
	])!)!
	session := db.open_session('main')!
	mut writes := storage.TypedWriteSet.new()
	for i in 0 .. 10000 {
		key := '${i:06}'
		mut data := storage.TypedRowData.new()
		data.set('id', key)
		data.set('label', 'item-${key}')
		data.set('seq', i64(i))
		writes.put('events', key.bytes(), data)
	}
	timer := time.new_stopwatch()
	result := session.apply_write_set(mut db, writes, storage.ChunkConfig.default(), storage.CommitMeta{})!
	write_us := timer.elapsed().microseconds()
	mut bytes := 0
	mut entries := 0
	for item in result.update.snapshot.tree.items()! {
		if item.key[0] == `i` {
			bytes += item.key.len
			entries++
		}
	}
	assert entries == 20000
	println('bulk_us=${write_us} key_bytes=${bytes}')
	for mode in ['range', 'point'] {
		mut samples := []i64{}
		for i in 0 .. 104 {
			start := (i * 97) % 9900
			sw := time.new_stopwatch()
			rows := if mode == 'range' {
				session.lookup_index_between_projected(mut db, 'events', 'labels',
					'item-${start:06}', 'item-${start + 63:06}', 64, ['label'])!
			} else {
				session.lookup_index(mut db, 'events', 'numbers', i64(start), 1)!
			}
			elapsed := sw.elapsed().microseconds()
			assert rows.len == if mode == 'range' { 64 } else { 1 }
			for j, row in rows {
				assert row.primary_key.bytestr() == '${start + j:06}'
			}
			if i >= 3 { samples << elapsed }
		}
		samples.sort()
		println('${mode} p50=${samples[50]} p95=${samples[95]}')
	}
}
