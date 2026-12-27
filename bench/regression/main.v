module main

import os
import storage

fn main() {
	cfg := storage.ChunkConfig.default()
	mut items := []storage.KVPair{cap: 8192}
	for i in 0 .. 8192 {
		items << storage.KVPair{ key: '${i:08}'.bytes(), value: 'benchmark-record-${i:08}'.bytes() }
	}
	tree := storage.Tree.build(items, cfg)!
	match os.args[1] {
		'point' {
			measure(30000, fn [tree, items] (i int) ! {
				row := items[(i * 7919) % items.len]
				if tree.get(row.key)!.value != row.value { return error('wrong point result') }
			})!
		}
		'range32' {
			measure(2000, fn [tree, items] (i int) ! {
				pos := (i * 3571) % (items.len - 32)
				rows := tree.range_scan(items[pos].key, items[pos + 32].key, 32)!
				if rows.len != 32 { return error('wrong range length') }
				for offset, row in rows {
					if row.value != items[pos + offset].value { return error('wrong range result') }
				}
			})!
		}
		'update' {
			value := 'replacement'.bytes()
			measure(300, fn [tree, items, cfg, value] (i int) ! {
				row := items[(i * 7919) % items.len]
				changed := tree.put(storage.KVPair{ key: row.key, value: value }, cfg)!
				if changed.get(row.key)!.value != value || tree.get(row.key)!.value != row.value {
					return error('write or snapshot isolation failed')
				}
			})!
		}
		else { panic('unknown scenario') }
	}
}
