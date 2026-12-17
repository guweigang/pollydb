// Run with v run scripts/tree_update_bench.v [rows] [rounds] [batch_width]
module main

import os
import time
import storage

fn main() {
	rows := (os.args[1] or { '50000' }).int()
	rounds := (os.args[2] or { '500' }).int()
	width := (os.args[3] or { '1' }).int()
	if rows < width || width < 1 || rounds < 1 {
		panic('expected rows >= batch_width >= 1 and rounds >= 1')
	}
	cfg := storage.ChunkConfig{}
	value := 'a'.repeat(80).bytes()
	mut items := []storage.KVPair{cap: rows}
	for i in 0 .. rows {
		items << storage.KVPair{ key: '${i:010}'.bytes(), value: value }
	}
	mut tree := storage.Tree.build_sorted_bulk(items, cfg)!
	initial := tree.nodes.len
	mut sw := time.new_stopwatch()
	for i in 0 .. rounds {
		replacement := '${i:010}${'b'.repeat(70)}'.bytes()
		if width == 1 {
			tree = tree.put(storage.KVPair{ key: items[rows / 2].key, value: replacement }, cfg)!
		} else {
			mut changes := []storage.Mutation{cap: width}
			for j in 0 .. width {
				changes << storage.Mutation.put(items[j * rows / width].key, replacement)
			}
			tree = tree.apply_mutations_no_duplicates(changes, cfg)!.tree
		}
	}
	elapsed := sw.elapsed().microseconds()
	println('rows=${rows} rounds=${rounds} width=${width} us=${elapsed} initial=${initial} retained=${tree.nodes.len} reachable=${tree.reachable_node_count()!} root=${tree.root.cid}')
}
