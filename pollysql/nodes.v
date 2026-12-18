module pollysql

import json2
import storage
import vsql

// Keep the existing scalar MARKDOWN_SELECTOR semantics. This variant exposes
// all distinct values in document order, as extracted by the native indexer.
fn sql_markdown_values(args []vsql.Value) !vsql.Value {
	if args.any(it.is_null) {
		return vsql.new_null_value(.is_varchar)
	}
	values := storage.markdown_selector_values(args[0].string_value(), args[1].string_value(),
		.string_)!
	mut texts := []string{}
	for value in values {
		texts << value as string
	}
	return vsql.new_varchar_value(json2.encode(texts))
}

// Dot-separated object keys and zero-based array indices. A present JSON
// null is the text "null"; an absent path or non-JSON input is SQL NULL.
fn sql_json_node(args []vsql.Value) !vsql.Value {
	missing := vsql.new_null_value(.is_varchar)
	if args.any(it.is_null) {
		return missing
	}
	path := args[1].string_value()
	if path.len > 256 {
		return error('JSON path too long')
	}
	mut node := json2.decode[json2.Any](args[0].string_value()) or { return missing }
	if path != '' {
		for part in path.split('.') {
			if part == '' {
				return missing
			}
			match node {
				map[string]json2.Any {
					obj := node as map[string]json2.Any
					node = obj[part] or { return missing }
				}
				[]json2.Any {
					items := node as []json2.Any
					index := part.int()
					if index < 0 || index.str() != part {
						return missing
					}
					node = items[index] or { return missing }
				}
				else {
					return missing
				}
			}
		}
	}
	return vsql.new_varchar_value(json2.encode(node))
}
