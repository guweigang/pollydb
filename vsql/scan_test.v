module vsql

fn test_scan_equality_accepts_simple_integer_predicates() ! {
	mut conn := open_memory()!
	conn.query('CREATE TABLE items (id BIGINT, size BIGINT)')!
	table_name := conn.resolve_identifier(new_table_identifier('items')!)
	table := conn.catalog().lookup_table(table_name)!
	for input in ['id = 7', '7 = items.id'] {
		stmt := conn.prepare('SELECT * FROM items WHERE ${input}')!.stmt as QueryExpression
		selection := stmt.body as QuerySpecification
		filter := scan_equality(selection.table_expression.where_clause, table, conn) or {
			panic('missing scan filter for ${input}')
		}
		assert filter.column == 'ID'
		assert filter.value.int_value() == 7
	}
	for input in ['id = size', 'id = 7 OR size = 3', 'id = 7.1'] {
		stmt := conn.prepare('SELECT * FROM items WHERE ${input}')!.stmt as QueryExpression
		selection := stmt.body as QuerySpecification
		assert scan_equality(selection.table_expression.where_clause, table, conn) == none
	}
}

fn test_simple_fetch_bounds_scan_before_projection() ! {
	mut conn := open_memory()!
	conn.query('CREATE TABLE items (id BIGINT)')!
	for input, expected in {
		'SELECT id FROM items FETCH FIRST 2 ROWS ONLY':               2
		'SELECT id FROM items OFFSET 3 ROWS FETCH FIRST 2 ROWS ONLY': 5
		'SELECT id FROM items ORDER BY id FETCH FIRST 2 ROWS ONLY':   0
		'SELECT id FROM items WHERE id > 1 FETCH FIRST 2 ROWS ONLY':  0
		'SELECT COUNT(*) FROM items FETCH FIRST 2 ROWS ONLY':         0
	} {
		stmt := conn.prepare(input)!.stmt as QueryExpression
		plan := create_query_expression_plan(stmt, map[string]Value{}, mut conn, Correlation{})!
		scan := plan.operations[0] as TableOperation
		assert scan.scan_limit == expected, input
	}
}

fn test_top_n_heap_matches_stable_reference_for_all_window_sizes() ! {
	mut conn := open_memory()!
	stmt := conn.prepare('SELECT 1 ORDER BY 1 ASC')!.stmt as QueryExpression
	mut reference := []int{}
	for rank in 0 .. 11 {
		for id in 0 .. 193 {
			if (id * 17) % 11 == rank {
				reference << id
			}
		}
	}
	for keep in [0, 1, 2, 3, 8, 17, 18, 63, 64, 192, 193, 194] {
		mut heap := OrderHeap{ specs: stmt.order, keep: keep }
		for id in 0 .. 193 {
			row := new_row({'ID': new_integer_value(id)})
			heap.offer(OrderedRow{row, [new_integer_value((id * 17) % 11)], i64(id)})!
			assert heap.items.len <= keep
		}
		mut ids := []int{}
		for row in heap.finish(keep / 3)! {
			ids << row.get_int('ID')!
		}
		end := if keep > reference.len { reference.len } else { keep }
		assert ids == reference[keep / 3..end], keep.str()
	}
}
