module pollysql

import vsql

fn test_native_document_node_functions() ! {
	md := vsql.new_varchar_value('## First\n\n## Second\n\n## First')
	path := vsql.new_varchar_value('heading_text:2')
	assert sql_markdown_values([md, path])!.string_value() == '["First","Second"]'
	assert sql_markdown_selector([md, path])!.string_value() == 'First'
	doc := vsql.new_varchar_value('{"items":[{"qty":3,"note":null}],"active":false}')
	assert sql_json_node([doc, vsql.new_varchar_value('items.0.qty')])!.string_value() == '3'
	assert sql_json_node([doc, vsql.new_varchar_value('items.0.note')])!.string_value() == 'null'
	assert sql_json_node([doc, vsql.new_varchar_value('active')])!.string_value() == 'false'
	for bad in ['items.1', 'items.-1', 'items.x', 'items..qty', 'items.0.missing'] {
		assert sql_json_node([doc, vsql.new_varchar_value(bad)])!.is_null
	}
}
