module main

import storage
import time

fn main() {
	cfg := storage.ChunkConfig.default()
	mut columns := [storage.ColumnDef.new('id', .string_, false)!,
		storage.ColumnDef.new('body', .string_, false)!]
	mut indexes := []storage.SchemaIndexDef{}
	for i in 0 .. 8 {
		columns << storage.ColumnDef.new('attr${i}', .string_, false)!
		indexes << storage.SchemaIndexDef.covering_projected('by_attr${i}', 'attr${i}', ['id'])!
	}
	table := storage.TableDef.new('docs', columns, ['id'])!
	schema := storage.TypedSchemaView.new(storage.TableView.new(storage.Tree{}, 'docs'), storage.TypedRowCodec.new(table))
	empty := storage.TypedIndexedSchemaView.new(schema, indexes)!
	mut seed := []storage.TypedWriteOp{}
	for i in 0 .. 1000 {
		key := '${i:05}'
		mut row := storage.TypedRowData.new()
		row.set('id', key)
		row.set('body', 'a')
		for j in 0 .. 8 { row.set('attr${j}', '${j}-${key}') }
		seed << storage.TypedWriteOp{ table_name: 'docs', primary_key: key.bytes(), row: row }
	}
	mut view := empty.apply_write_ops(seed, cfg)!.view
	mut us := []i64{}
	for i in 0 .. 101 {
		mut row := seed[i].row.clone()
		row.set('body', 'updated')
		sw := time.new_stopwatch()
		view = view.put(seed[i].primary_key, row, cfg)!
		elapsed := sw.elapsed().microseconds()
		if i > 0 { us << elapsed }
		seed[i] = storage.TypedWriteOp{ table_name: 'docs', primary_key: seed[i].primary_key, row: row }
	}
	expected := empty.apply_write_ops(seed, cfg)!.view
	assert view.schema.table.tree.items()! == expected.schema.table.tree.items()!
	us.sort()
	println('p50_us=${us[49]} p95_us=${us[94]} root=${view.schema.table.tree.root.cid}')
}
