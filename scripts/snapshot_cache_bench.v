module main

import os
import storage
import time

fn main() {
	dir := os.join_path(os.vtmp_dir(), 'snapshot-cache-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	cfg := storage.ChunkConfig.default()
	mut pairs := []storage.KVPair{}
	for i in 0 .. 10000 {
		pairs << storage.KVPair{ key: '${i:05}'.bytes(), value: '${i:080}'.bytes() }
	}
	mut store := storage.PersistentNodeStore.open(os.join_path(dir, 'nodes'))!
	defer { store.close() }
	mut tree := storage.Tree.build_sorted(pairs, cfg)!
	store.put_tree(tree)!
	mut roots := [tree.root.cid]
	for i in 1 .. 16 {
		next := tree.put(storage.KVPair{ key: pairs[9999].key, value: 'revision-${i}'.bytes() }, cfg)!
		store.put_delta(tree, next)!
		tree = next
		roots << tree.root.cid
	}
	store.checkpoint()!
	for scatter in [false, true] {
		mut samples := []i64{}
		for i in 0 .. 2100 {
			want := pairs[if scatter { (i * 137) % 9999 } else { 0 }]
			sw := time.new_stopwatch()
			got := storage.Tree.lookup_in_byte_store(roots[i % roots.len], want.key, mut store)!
			elapsed := sw.elapsed().nanoseconds()
			assert got == want
			if i >= 100 { samples << elapsed }
		}
		samples.sort()
		println('scatter=${scatter} p50_ns=${samples[999]} p95_ns=${samples[1899]}')
	}
	$if cache_stats ? {
		println(store.read_cache_stats())
	}
}
