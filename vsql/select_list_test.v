module vsql

fn test_mixed_wildcards_report_syntax_errors_without_aborting_parser() ! {
	mut db := open_memory()!
	defer { db.close() }
	for fields in ['a.*, a.id', 'a.id, a.*', '*, a.id', 'a.*, b.*'] {
		db.prepare('SELECT ${fields} FROM item a') or {
			assert err.code() == sqlstate_to_int('42601')
			db.prepare('SELECT a.* FROM item a')!
			db.prepare('SELECT a.id, a.price FROM item a')!
			continue
		}
		assert false, 'expected a syntax error for ${fields}'
	}
}
