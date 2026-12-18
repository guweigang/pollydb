module storage

import os

fn test_table_projection_applies_to_cursor_reads_and_preserves_checks() ! {
	dir := os.join_path(os.vtmp_dir(), 'table-projection-${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut db := PersistentDatabase.init(dir, 'main')!
	defer { db.close() or {} }
	table := TableDef.new('items', [
		ColumnDef.new('id', .i64_, false)!,
		ColumnDef.new('body', .bytes_, false)!,
		ColumnDef.new('label', .string_, true)!,
	], ['id'])!
	db.register_table(TypedTableSpec.new(table, [])!)!
	session := db.open_session('main')!
	mut writes := TypedWriteSet.new()
	for i in 0 .. 4 {
		mut row := TypedRowData.new()
		row.set('id', i64(i))
		row.set('body', []u8{len: 4096, init: 124})
		if i == 0 { row.set_null('label') } else { row.set('label', 'item${i}') }
		writes.put('items', i.str().bytes(), row)
	}
	session.apply_write_set(mut db, writes, ChunkConfig.default(), CommitMeta{})!
	mut reader := session.table_reader(mut db, 'items')!
	mut scan := reader.scan_cursor(2)!
	tx := session.begin_working_set(mut db)!
	mut staged := tx.table_cursor('items', [], 0)!
	mut columns := ['label']
	scan.project(columns)!
	staged.project(columns)!
	columns[0] = 'body'
	mut rejected := false
	scan.project(['unknown']) or { rejected = true }
	assert rejected
	first, ok := scan.next_row()!
	assert ok && first.primary_key.bytestr() == '0'
	assert first.data.get('label')! is NullValue
	assert !first.data.has('body') && !first.data.has('id')
	assert staged.peek()! == first
	assert staged.next()! == first
	second, more := scan.next_row()!
	assert more && second.data.get('label')! == ColumnValue('item1')
	assert staged.current()! == first
	assert staged.peek()! == second
	actual, present := staged.next_row()!
	assert present && actual == second
	_, found := scan.next_row()!
	assert !found
	rest := staged.collect(0)!
	assert rest.len == 2 && !rest[0].data.has('body')
	staged.seek('1'.bytes())!
	staged.project([])!
	restored := staged.next()!
	assert restored.data.has('body')
	codec := TypedRowCodec.new(table)
	projection := codec.table_projection(['label'])!
	mut invalid := codec.encode(restored.data)!
	invalid[4] = 0
	projection.decode(codec, invalid) or {
		assert err.msg().contains('required column missing')
		return
	}
	assert false, 'omitted required column was not validated'
}

fn test_point_read_distinguishes_missing_rows_from_damaged_storage() ! {
	table := TableDef.new('items', [ColumnDef.new('id', .i64_, false)!, ColumnDef.new('name', .string_, false)!], ['id'])!
	codec := TypedRowCodec.new(table)
	mut row := TypedRowData.new()
	row.set('id', i64(1))
	row.set('name', 'one')
	mut data := TableView.new(Tree{}, 'items')
	data = data.put('1'.bytes(), codec.encode(row)!, ChunkConfig.default())!
	data = data.put('10'.bytes(), [u8(1)], ChunkConfig.default())!
	view := TypedSchemaView.new(data, codec)
	item, found := view.find_row('1'.bytes(), ['name'])!
	assert found && item.primary_key.bytestr() == '1'
	assert item.data.get('name')! == ColumnValue('one') && !item.data.has('id')
	for key in ['0','100','2'] {
		_, exists := view.find_row(key.bytes(), [])!
		assert !exists
	}
	mut damaged := false
	view.find_row('10'.bytes(), []) or {
		assert err.msg().contains('payload too short')
		damaged = true
	}
	assert damaged
	missing := TypedSchemaView.new(TableView.new(Tree{root: data.tree.root}, 'items'), codec)
	missing.find_row('1'.bytes(), []) or {
		assert err.msg().contains('root node not found')
		return
	}
	assert false, 'missing node treated as missing row'
}
