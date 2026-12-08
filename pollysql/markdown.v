module pollysql

import storage
import vsql

fn open_sql_backend(backend &PollyBackend) !&vsql.Connection {
	mut connection := vsql.open_backend('POLLYDB', backend)!
	connection.register_function('MARKDOWN_SELECTOR(VARCHAR, VARCHAR) VARCHAR', sql_markdown_selector)!
	connection.register_function('MARKDOWN_METRIC(VARCHAR, VARCHAR) BIGINT', sql_markdown_metric)!
	return connection
}

fn sql_markdown_selector(args []vsql.Value) !vsql.Value {
	if args.any(it.is_null) {
		return vsql.new_null_value(.is_varchar)
	}
	values := storage.markdown_selector_values(args[0].string_value(), args[1].string_value(),
		.string_)!
	value := values[0] or { return vsql.new_null_value(.is_varchar) }
	return vsql.new_varchar_value(value as string)
}

fn sql_markdown_metric(args []vsql.Value) !vsql.Value {
	if args.any(it.is_null) {
		return vsql.new_null_value(.is_bigint)
	}
	values := storage.markdown_selector_values(args[0].string_value(), args[1].string_value(),
		.i64_)!
	return vsql.new_bigint_value(values[0] as i64)
}
