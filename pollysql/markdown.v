module pollysql

import encoding.hex
import storage
import vsql

fn open_sql_backend(mut backend PollyBackend) !&vsql.Connection {
	mut connection := vsql.open_backend('POLLYDB', &backend)!
	connection.set_current_branch_provider(fn [backend] () string {
		return backend.branch
	})
	backend.connection = connection

	if backend.local == none {
		for typ in ['SMALLINT', 'INTEGER', 'BIGINT', 'VARCHAR'] {
			connection.register_function('POLLY_MAKE_REF(VARCHAR, ${typ}, VARCHAR) VARCHAR', fn [mut backend] (args []vsql.Value) !vsql.Value {
				return backend.make_ref(args)
			})!
		}
		connection.set_commit_message_handler(fn [mut backend] (message string) ! {
			backend.commit_message = message
		})
		connection.set_branch_change_handler(fn [mut backend] (change vsql.BranchChange) ! {
			backend.stage_branch_change(change)!
		})
	}
	if backend.local == none && backend.s3_repository == none {
		connection.register_function('POLLY_BLOB_DOWNLOAD(BLOB, VARCHAR) VARCHAR', fn [backend] (args []vsql.Value) !vsql.Value {
			if args.any(it.is_null) { return vsql.new_null_value(.is_varchar) }
			source := args[0].blob_source or { return error('expected a stored BLOB') }
			ref := storage.decode_blob_ref(hex.decode(source.ref)!)!
			return vsql.new_varchar_value(backend.db.blob_store().download_ticket(ref, args[1].string_value())!)
		})!
		connection.register_function('POLLY_BLOB_UPLOAD(VARCHAR) BLOB', fn [mut backend] (args []vsql.Value) !vsql.Value {
			if args[0].is_null {
				return vsql.new_null_value(.is_blob)
			}
			store := backend.db.blob_store()
			ref := store.bind_pinned(backend.branch, args[0].string_value(), mut backend.blob_pins) or {
				return error_with_code('invalid or expired BLOB upload', vsql.sqlstate_to_int('22023'))
			}
			return stored_blob(store, ref)
		})!
	}
	connection.register_function('POLLY_BLOB_SHA256(BLOB) VARCHAR', sql_blob_sha256)!
	connection.register_function('POLLY_BLOB_HEX(BLOB, INTEGER, INTEGER) VARCHAR', sql_blob_hex)!
	connection.register_function('POLLY_BLOB_HEX(BLOB, BIGINT, INTEGER) VARCHAR', sql_blob_hex)!
	connection.register_function('MARKDOWN_SELECTOR(VARCHAR, VARCHAR) VARCHAR', sql_markdown_selector)!
	connection.register_function('MARKDOWN_METRIC(VARCHAR, VARCHAR) BIGINT', sql_markdown_metric)!
	connection.register_function('MARKDOWN_VALUES(VARCHAR, VARCHAR) VARCHAR', sql_markdown_values)!
	connection.register_function('POLLY_JSON_NODE(VARCHAR, VARCHAR) VARCHAR', sql_json_node)!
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
