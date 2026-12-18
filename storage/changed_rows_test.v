module storage

import os
import time

fn change_spec(name string) !TypedTableSpec {
	return TypedTableSpec.new(TableDef.new(name, [ColumnDef.new('id', .string_, false)!], ['id'])!, [])!
}

fn change_fixture(n int, cfg ChunkConfig) !Tree {
	mut pairs := []KVPair{cap: n}
	for i in 0 .. n {
		pairs << KVPair{ key: encode_table_row_key('docs', '${i:07}'.bytes()), value: 'value-${i}'.bytes() }
	}
	return Tree.build_sorted(pairs, cfg)
}

fn test_exact_changes_across_rechunking_and_binary_keys() ! {
	cfg := ChunkConfig{ min_size: 128, max_size: 256 }
	specs := [change_spec('docs')!, change_spec('docs2')!]
	base := change_fixture(500, cfg)!
	binary := [u8(0), 255, 124, 0]
	removed := '0000020'.bytes()
	updated := '0000400'.bytes()
	mut next := base.delete(encode_table_row_key('docs', removed), cfg)!
	next = next.put(KVPair{ key: encode_table_row_key('docs', updated), value: 'updated'.repeat(24).bytes() }, cfg)!
	next = next.put(KVPair{ key: encode_table_row_key('docs2', binary), value: [u8(1)] }, cfg)!
	next = next.put(KVPair{ key: encode_table_row_key('other', binary), value: [u8(2)] }, cfg)!
	next = next.put(KVPair{ key: IndexView.new(Tree{}, 'docs', 'idx').key_for(updated, removed), value: [u8(3)] }, cfg)!
	expected := {
		'docs':  {
			removed.hex(): removed
			updated.hex(): updated
		}
		'docs2': {
			binary.hex(): binary
		}
	}
	assert collect_changed_typed_rows_exact(specs, base, next)! == expected
	assert collect_changed_typed_rows_exact(specs, next, base)! == expected
	assert collect_changed_typed_rows_exact(specs, next, next)!.len == 0
	assert collect_changed_typed_rows_exact(specs, Tree{}, base)!['docs'].len == 500
	assert collect_changed_typed_rows_exact(specs, next, Tree{})!['docs'].len == 499
	repacked := Tree.build_sorted(base.items()!, ChunkConfig.default())!
	assert repacked.root.cid != base.root.cid
	assert collect_changed_typed_rows_exact(specs, base, repacked)!.len == 0
	broken := Tree{ root: base.root }
	collect_changed_typed_rows_exact(specs, broken, Tree{}) or {
		assert err.msg().contains('missing diff node')
		return
	}
	assert false
}

fn test_exact_changes_benchmark() ! {
	if os.getenv('POLLY_BENCH_CHANGED_ROWS') != '1' { return }
	cfg := ChunkConfig.default()
	specs := [change_spec('docs')!]
	for n in [10000, 100000] {
		base := change_fixture(n, cfg)!
		key := '${n / 2:07}'.bytes()
		next := base.put(KVPair{ key: encode_table_row_key('docs', key), value: 'changed'.bytes() }, cfg)!
		mut us := []i64{}
		for i in 0 .. 22 {
			sw := time.new_stopwatch()
			rows := collect_changed_typed_rows_exact(specs, base, next)!
			elapsed := sw.elapsed().microseconds()
			assert rows['docs'].len == 1 && rows['docs'][key.hex()] == key
			if i > 0 { us << elapsed }
		}
		us.sort()
		eprintln('rows=${n} p50_us=${us[10]} p95_us=${us[19]}')
	}
}
