module storage

import os
import sync

fn cache_trees() !(Tree, Tree) {
	cfg := ChunkConfig{ min_size: 128, max_size: 256 }
	mut rows := []KVPair{}
	for i in 0 .. 512 {
		rows << KVPair{ key: '${i:04}'.bytes(), value: 'entry-${i}'.bytes() }
	}
	old := Tree.build_sorted(rows, cfg)!
	next := old.put(KVPair{ key: rows.last().key, value: 'modified'.bytes() }, cfg)!
	return old, next
}

fn test_shared_nodes_pending_priority_and_reader_ownership() ! {
	dir := os.join_path(os.vtmp_dir(), 'read-cache-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'nodes')
	mut store := PersistentNodeStore.open(path)!
	old, next := cache_trees()!
	store.put_tree(old)!
	cid := old.root.cid.bytes()
	mut pending := store.get_bytes(cid)!
	pending[0]++
	assert store.get_bytes(cid)! != pending
	assert store.read_cache_stats().entries == 0
	store.checkpoint()!
	mut raw := store.get_bytes(cid)!
	raw[0]++
	assert store.get_bytes(cid)! != raw
	assert store.read_cache_stats().hits == 1
	store.put_delta(old, next)!
	assert Tree.lookup_in_byte_store(next.root.cid, '0511'.bytes(), mut store)!.value.bytestr() == 'modified'
	store.checkpoint()!
	key := '0000'.bytes()
	want := Tree.lookup_in_byte_store(old.root.cid, key, mut store)!
	before := store.read_cache_stats()
	mut reader := store
	assert Tree.lookup_in_byte_store(next.root.cid, key, mut reader)! == want
	after := store.read_cache_stats()
	assert after.hits > before.hits && after.misses > before.misses
	assert Tree.lookup_in_byte_store(old.root.cid, '0511'.bytes(), mut reader)!.value.bytestr() == 'entry-511'
	assert Tree.lookup_in_byte_store(next.root.cid, '0511'.bytes(), mut store)!.value.bytestr() == 'modified'
	mut other := PersistentNodeStore.open_high_throughput(os.join_path(dir, 'other'))!
	defer { other.close() }
	assert other.read_cache_stats().entries == 0
	mut missing := false
	other.get_bytes(cid) or { missing = true }
	assert missing && other.read_cache_stats().entries == 0
	other.put(old.root_node()!)!
	assert other.get_bytes(cid)! == old.root_node()!.data
	assert other.read_cache_stats().entries == 0
	store.close()
	assert store.read_cache_stats().entries == 0
	mut reopened := PersistentNodeStore.open(path)!
	defer { reopened.close() }
	assert reopened.read_cache_stats().entries == 0
	assert Tree.lookup_in_byte_store(old.root.cid, key, mut reopened)! == want
}

fn test_node_cache_fifo_enforces_byte_and_entry_limits() ! {
	mut cache := &NodeReadCache{ byte_limit: 10, entry_limit: 3 }
	for i in 0 .. 30 {
		key := '${i:02}'
		cache.put(key, [u8(i)])
		cache.put(key, [u8(i)])
		assert (cache.get(key) or { panic('cache miss') }) == [u8(i)]
		assert cache.bytes <= 10 && cache.values.len <= 3
	}
	assert cache.evictions == 27
	cache.put('big', []u8{len: 8})
	assert cache.values.len == 3
	cache.put('x', []u8{len: 9})
	assert cache.bytes == 10 && cache.values.len == 1
	assert cache.get('29') == none
	assert cache.evictions == 30
}

fn check_snapshot_reads(source PersistentNodeStore, root string, last string) bool {
	mut reader := source
	for i in 0 .. 400 {
		key := if i % 2 == 0 { '0511' } else { '0000' }
		row := Tree.lookup_in_byte_store(root, key.bytes(), mut reader) or { return false }
		if row.value.bytestr() != (if key == '0511' { last } else { 'entry-0' }) { return false }
	}
	return true
}

fn test_published_readers_share_cache_during_eviction() ! {
	dir := os.join_path(os.vtmp_dir(), 'read-cache-threads-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	mut store := PersistentNodeStore.open(os.join_path(dir, 'nodes'))!
	defer { store.close() }
	old, next := cache_trees()!
	store.put_tree(old)!
	store.put_delta(old, next)!
	store.checkpoint()!
	store.chunks.published_read_lock = sync.new_mutex()
	store.read_cache = &NodeReadCache{ entry_limit: 5 }
	mut threads := []thread bool{}
	for _ in 0 .. 2 {
		threads << spawn check_snapshot_reads(store, old.root.cid, 'entry-511')
		threads << spawn check_snapshot_reads(store, next.root.cid, 'modified')
	}
	for ok in threads.wait() {
		assert ok
	}
	stats := store.read_cache_stats()
	assert stats.entries == 5 && stats.evictions > 0
}

fn test_commit_cache_tracks_cid_and_skips_pending_records() ! {
	dir := os.join_path(os.vtmp_dir(), 'commit-cache-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	mut store := PersistentCommitStore.open(os.join_path(dir, 'commits'))!
	defer { store.close() }
	a := Commit.new_with_virtual_roots('one', ['parent'], CommitMeta{ timestamp: 1 }, [VirtualRootRef{ name: 'view', root_cid: 'index', fresh: true }])
	b := Commit.new_with_virtual_roots('two', [a.cid], CommitMeta{ timestamp: 2 }, [])
	store.put(a)!
	assert store.get(a.cid)! == a
	assert store.recent.cid == ''
	store.checkpoint()!
	assert store.get(a.cid)! == a
	assert store.recent.cid == a.cid
	assert store.get(a.cid)! == a
	store.put(b)!
	assert store.get(b.cid)! == b
	assert store.recent.cid == a.cid
	store.checkpoint()!
	assert store.get(b.cid)! == b
	assert store.recent.cid == b.cid
	assert store.get(a.cid)! == a
}

fn test_catalog_readers_share_only_immutable_node_cache() ! {
	dir := os.join_path(os.vtmp_dir(), 'cache-published-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	old, _ := cache_trees()!
	db.commit_to_branch('main', old, CommitMeta{ timestamp: 1 })!
	db.close()!
	mut a := PersistentDatabase.open_catalog_snapshot(dir, 'main')!
	defer { a.close_without_checkpoint() }
	mut b := PersistentDatabase.open_catalog_snapshot(dir, 'main')!
	defer { b.close_without_checkpoint() }
	a.index_counts.put('probe', 5)
	assert b.index_counts.get('probe') == none
	before := b.engine.repository.node_store.read_cache_stats()
	cid := old.root.cid.bytes()
	assert a.engine.repository.node_store.get_bytes(cid)! == old.root_node()!.data
	assert b.engine.repository.node_store.get_bytes(cid)! == old.root_node()!.data
	assert b.engine.repository.node_store.read_cache_stats().hits > before.hits
}
