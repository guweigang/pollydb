module pollysql

import storage
import vsql

fn open_sql_backend(mut backend PollyBackend) !&vsql.Connection {
	mut connection := vsql.open_backend('POLLYDB', &backend)!
	connection.set_current_branch_provider(fn [backend] () string {
		return backend.branch
	})
	backend.connection = connection

	if backend.local == none {
		connection.set_commit_message_handler(fn [mut backend] (message string) ! {
			backend.commit_message = message
		})
		connection.set_branch_change_handler(fn [mut backend] (change vsql.BranchChange) ! {
			backend.stage_branch_change(change)!
		})
	}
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
