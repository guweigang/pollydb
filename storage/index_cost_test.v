module storage

import core
import os

struct RangeProbe {
	nodes TreeNodeIndex
mut:
	reads int
}

fn (mut probe RangeProbe) get_bytes(cid []u8) ![]u8 {
	probe.reads++
	return (probe.nodes.get(cid.bytestr()) or { return error('missing node') }).data
}

fn test_range_counts_match_half_open_slices_and_cache_binary_endpoints() ! {
	cfg := ChunkConfig{ min_size: 128, max_size: 256 }
	mut items := []KVPair{}
	for i in 0 .. 700 {
		items << KVPair{ key: [u8(1), 0, u8(i / 256), u8(i % 256)], value: 'payload'.bytes() }
	}
	tree := Tree.build_sorted(items, cfg)!
	mut probe := RangeProbe{ nodes: tree.nodes }
	mut cache := core.FifoCache[int]{ capacity: 2 }
	for a in [0, 1, 13, 250, 511, 699] {
		for b in [0, 1, 2, 14, 251, 512, 699, 700] {
			end := if b == 700 { []u8{} } else { items[b].key }
			count := index_range_count(tree.root.cid, items[a].key, end, mut probe, mut cache)!
			assert count == (if b > a { b - a } else { 0 })
			reads := probe.reads
			assert index_range_count(tree.root.cid, items[a].key, end, mut probe, mut cache)! == count
			assert probe.reads == reads
		}
	}
	probe.reads = 0
	assert index_range_count(tree.root.cid, items[3].key, items[695].key, mut probe, mut cache)! == 692
	assert probe.reads < tree.nodes.len / 2
	other := tree.delete(items[250].key, cfg)!
	mut changed := RangeProbe{ nodes: other.nodes }
	assert index_range_count(other.root.cid, items[3].key, items[695].key, mut changed, mut cache)! == 691
	assert changed.reads > 0
}

fn test_compat_cost_choice_and_transaction_agree_for_numeric_ranges() ! {
	dir := os.join_path(os.vtmp_dir(), 'compat-cost-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	table := TableDef.new('events', [ColumnDef.new('id', .string_, false)!,
		ColumnDef.new('grp', .i64_, false)!, ColumnDef.new('seq', .i64_, false)!], ['id'])!
	db.register_table(TypedTableSpec.new(table, [SchemaIndexDef.new('groups', 'grp')!,
		SchemaIndexDef.new('seqs', 'seq')!])!)!
	session := db.open_session('main')!
	mut writes := TypedWriteSet.new()
	for i in 0 .. 130 {
		key := '${i:03}'
		mut row := TypedRowData.new()
		row.set('id', key)
		row.set('grp', i64(1))
		row.set('seq', i64(i))
		writes.put('events', key.bytes(), row)
	}
	session.apply_write_set(mut db, writes, ChunkConfig.default(), CommitMeta{ timestamp: 1 })!
	req := QueryRequest{ table_name: 'events', filters: [QueryFilter.eq('grp', i64(1)),
		QueryFilter.between('seq', i64(124), i64(127))], limit: 2 }
	page := session.query_page(mut db, req)!
	assert page.plan.index_name == 'seqs'
	assert page.plan.index_choice.ranges.map(it.entries) == [130, 4]
	assert page.rows.map(it.primary_key.bytestr()) == ['124', '125']
	tx := session.begin_working_set(mut db)!
	assert tx.query_page(req)!.plan.index_choice == page.plan.index_choice
	second := QueryRequest{ ...req, continuation_token: page.cursor.next_continuation_token }
	assert tx.query_page(second)!.rows.map(it.primary_key.bytestr()) == ['126', '127']
	assert session.query_page(mut db, second)!.rows == tx.query_page(second)!.rows
}

fn test_sql_index_proof_ignores_only_unused_json_type() ! {
	table := TableDef.new('events', [
		ColumnDef.new('id', .i64_, false)!,
		ColumnDef.new('grp', .i64_, false)!,
		ColumnDef.new('score', .i64_, false)!,
	], ['id'])!
	native := SchemaIndexDef{ name: 'pair', column: 'grp', key_columns: ['grp', 'score'] }
	spec := TypedTableSpec.new(table, [native])!
	base := SchemaIndexDef.new('pair', 'grp')!
	reopened := SchemaIndexDef{ ...base, key_columns: native.key_columns }
	proof := sql_index_readiness_name(spec, native)
	assert proof == sql_index_readiness_name(spec, reopened)
	assert proof != sql_index_readiness_name(spec, base)
	assert proof != sql_index_readiness_name(spec, SchemaIndexDef{ ...reopened, key_columns: ['grp', 'id'] })
	assert proof != sql_index_readiness_name(spec, SchemaIndexDef{ ...reopened, stores_row: true })
	selector := SchemaIndexDef{ ...base, markdown_selector: 'title' }
	assert sql_index_readiness_name(spec, selector) != sql_index_readiness_name(spec, SchemaIndexDef{ ...selector, json_field_type: .i64_ })
}
