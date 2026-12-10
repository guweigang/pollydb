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
