// Compile with -d merkle_delta for Tree.delta, or without it for Tree.diff.
module main

import os
import storage
import time

fn main() {
	count := (os.args[1] or { '50000' }).int()
	rounds := (os.args[2] or { '100' }).int()
	if count < 16 || rounds < 1 {
		panic('expected at least 16 rows and a positive round count')
	}
	cfg := storage.ChunkConfig{}
	mut items := []storage.KVPair{cap: count}
	for i in 0 .. count {
		items << storage.KVPair{ key: '${i:010}'.bytes(), value: '${i:080}'.bytes() }
	}
	base := storage.Tree.build_sorted(items, cfg)!
	next := base.put(storage.KVPair{ key: items[count / 2].key, value: 'x'.repeat(80).bytes() }, cfg)!
	mut checksum := 0
	mut sw := time.new_stopwatch()
	for _ in 0 .. rounds {
		diff := $if merkle_delta ? {
			base.delta(next)
		} $else {
			base.diff(next)
		}
		checksum += diff.added_cids.len + diff.removed_cids.len
	}
	diff_us := sw.elapsed().microseconds()
	mut tree := base
	sw.restart()
	for i in count .. count + rounds {
		tree = tree.append_sorted_bulk_with_timings([storage.KVPair{ key: '${i:010}'.bytes(), value: '${i:080}'.bytes() }], cfg)!.tree
	}
	append_us := sw.elapsed().microseconds()
	// Correctness checks stay outside both timed regions.
	for i in count .. count + rounds {
		items << storage.KVPair{ key: '${i:010}'.bytes(), value: '${i:080}'.bytes() }
	}
	assert tree.items()! == items
	$if merkle_delta ? {
		assert tree.root == storage.Tree.build_sorted(items, cfg)!.root
	}
	println('rows=${count} rounds=${rounds} nodes=${base.nodes.len} diff_us=${diff_us} append_us=${append_us} changed=${checksum} base=${base.root.cid} next=${next.root.cid} appended=${tree.root.cid}')
}
