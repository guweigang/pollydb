module main

import storage
import time

fn main() {
	for n in [4, 16, 128, 10000] {
		mut items := []storage.KVPair{cap: n}
		for i in 0 .. n {
			items << storage.KVPair{ key: 'user:${i:08}'.bytes(), value: '${i:08}'.bytes() }
		}
		tree := storage.Tree.build_sorted(items, storage.ChunkConfig.default())!
		mut store := storage.MemoryNodeStore.new()
		store.put_tree(tree)!
		mut sw := time.new_stopwatch()
		for i in 0 .. 2000 {
			item := items[(i * 137) % n]
			assert tree.get(item.key)! == item
		}
		get_us := sw.elapsed().microseconds()
		sw.restart()
		for i in 0 .. 2000 {
			item := items[(i * 137) % n]
			assert storage.Tree.lookup_in_byte_store(tree.root.cid, item.key, mut store)! == item
		}
		lookup_us := sw.elapsed().microseconds()
		sw.restart()
		for i in 0 .. 2000 {
			idx := (i * 137) % (n - 1)
			reverse := i % 2 == 1
			result := storage.Tree.ordered_scan_in_byte_store(tree.root.cid, items[idx].key, items[idx + 1].key, 1, reverse, mut store)!
			assert result.len == 1 && result[0] == items[idx]
		}
		println('rows=${n} get_us=${get_us} lookup_us=${lookup_us} scan_us=${sw.elapsed().microseconds()}')
	}
}
