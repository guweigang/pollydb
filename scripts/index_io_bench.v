// Run on 69beb44 without -d batch_io and on the optimized tree with it.
module main

import os
import query
import storage
import time

struct CountedStore {
mut:
	store storage.PersistentNodeStore
	reads int
}

fn (mut source CountedStore) get_bytes(cid []u8) ![]u8 {
	source.reads++
	return source.store.get_bytes(cid)
}

fn report(label string, mut samples []i64, detail string) {
	samples.sort()
	println('${label} p50_us=${samples[(samples.len - 1) / 2]} p95_us=${samples[(samples.len * 95 - 1) / 100]} ${detail}')
}

fn main() {
	n := (os.args[1] or { '10000' }).int()
	rounds := (os.args[2] or { '21' }).int()
	assert n >= 1024 && rounds > 0
	dir := os.join_path(os.vtmp_dir(), 'index-io-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	println('rows=${n} rounds=${rounds}')
	cfg := storage.ChunkConfig.default()
	mut items := []storage.KVPair{cap: n}
	for i in 0 .. n {
		items << storage.KVPair{ key: '${i:010}'.bytes(), value: '${i:080}'.bytes() }
	}
	mut tree := storage.Tree.build_sorted(items, cfg)!
	mut source := CountedStore{ store: storage.PersistentNodeStore.open(os.join_path(dir, 'nodes'))! }
	source.store.put_tree(tree)!
	source.store.checkpoint()!
	mut writes := []i64{}
	mut added := 0
	for i in 0 .. rounds + 1 {
		next := tree.put(storage.KVPair{ key: items[n / 2].key, value: 'v${i:079}'.bytes() }, cfg)!
		sw := time.new_stopwatch()
		diff := $if batch_io ? {
			source.store.put_delta(tree, next)!
		} $else {
			full := tree.diff(next)
			source.store.put_tree(next)!
			full
		}
		elapsed := sw.elapsed().microseconds()
		if i > 0 { writes << elapsed }
		added += diff.added_cids.len
		tree = next
	}
	report('persist', mut writes, 'nodes=${tree.nodes.len} added=${added} journal_bytes=${source.store.pending_journal_records().len} root=${tree.root.cid}')
	for scattered in [false, true] {
		mut keys := [][]u8{}
		mut expected := []storage.KVPair{}
		for i in 0 .. 512 {
			slot := (i * 137) % 512
			// Leave the edited row out of both fixtures.
			offset := if scattered { slot * (n / 512) } else { slot }
			pos := if offset == n / 2 { offset + 1 } else { offset }
			expected << items[pos]
			keys << items[pos].key
		}
		// Count separately. Wrapping the store bypasses its borrowed layout
		// fast path and would add a full node copy to every timed read.
		source.reads = 0
		assert lookup_batch(tree.root.cid, keys, mut source)! == expected
		mut reads := []i64{}
		for i in 0 .. rounds + 1 {
			sw := time.new_stopwatch()
			result := lookup_batch(tree.root.cid, keys, mut source.store)!
			elapsed := sw.elapsed().microseconds()
			if i > 0 { reads << elapsed }
			for j, item in result {
				assert item == expected[j]
			}
			assert result.len == keys.len
		}
		report(if scattered { 'scattered' } else { 'lookup' }, mut reads, 'keys=${keys.len} node_reads=${source.reads}')
	}
	source.store.close()
	if (os.args[3] or { '' }) == 'lookup-only' { return }
	db_dir := os.join_path(dir, 'db')
	mut db := storage.PersistentDatabase.init(db_dir, 'main')!
	table := storage.TableDef.new('events', [
		storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('bucket', .string_, false)!,
		storage.ColumnDef.new('flag', .string_, false)!,
	], ['id'])!
	db.register_table(storage.TypedTableSpec.new(table, [storage.SchemaIndexDef.covering('by_bucket', 'bucket')!])!)!
	session := db.open_session('main')!
	mut seed := storage.TypedWriteSet.new()
	for i in 0 .. n {
		key := '${i:010}'
		mut row := storage.TypedRowData.new()
		row.set('id', key)
		row.set('bucket', 'b')
		row.set('flag', if i % 10 == 0 { 'yes' } else { 'no' })
		seed.put('events', key.bytes(), row)
	}
	session.apply_write_set(mut db, seed, cfg, storage.CommitMeta{ message: 'seed' })!
	db.close()!
	mut database := query.open_database(db_dir, 'main')!
	defer { database.close() or {} }
	s := database.begin_session('main')!
	req := query.Request{ table_name: 'events', filters: [
		query.Filter.eq('bucket', query.QueryValue.string_value('b')),
		query.Filter.eq('flag', query.QueryValue.string_value('yes')),
	], limit: 10 }
	mut pages := []i64{}
	mut fetched := 0
	mut detail := ''
	for i in 0 .. rounds + 1 {
		sw := time.new_stopwatch()
		page := query.query_page_profiled(s, mut database, req)!
		elapsed := sw.elapsed().microseconds()
		if i > 0 { pages << elapsed }
		assert page.page.rows.len == 10 && page.page.cursor.has_more
		for j, row in page.page.rows {
			assert row.primary_key.bytestr() == '${j * 10:010}'
		}
		fetched = page.timings.fetched_rows
		$if profile_io ? {
			stats := page.timings.index_scan
			assert stats.measured && stats.batches == 2 && stats.candidate_rows == 128
			assert stats.base_rows == 0 && stats.evaluated_rows == 101 && stats.matched_rows == 11
			assert stats.stopped_at_limit
			detail = ' candidates=${stats.candidate_rows} evaluated=${stats.evaluated_rows} base_rows=${stats.base_rows}'
		}
	}
	report('limit', mut pages, 'fetched=${fetched}${detail}')
}

fn lookup_batch(root string, keys [][]u8, mut source storage.NodeByteStore) ![]storage.KVPair {
	$if batch_io ? {
		return storage.Tree.multi_get_in_byte_store(root, keys, mut source)
	} $else {
		mut result := []storage.KVPair{cap: keys.len}
		for key in keys {
			result << storage.Tree.lookup_in_byte_store(root, key, mut source)!
		}
		return result
	}
}
