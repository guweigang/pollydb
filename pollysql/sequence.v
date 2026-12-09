module pollysql

import storage
import vsql

fn storage_sequence(sequence vsql.Sequence) storage.SQLSequence {
	return storage.SQLSequence{
		schema:        sequence.name.schema_name
		name:          sequence.name.entity_name
		current_value: sequence.current_value
		start_value:   sequence.start_value
		pending:       sequence.pending
		increment_by:  sequence.increment_by
		cycle:         sequence.cycle
		has_min_value: sequence.has_min_value
		min_value:     sequence.min_value
		has_max_value: sequence.has_max_value
		max_value:     sequence.max_value
	}
}

fn sql_sequence(sequence storage.SQLSequence) vsql.Sequence {
	return vsql.Sequence{
		name:          vsql.Identifier{
			catalog_name: 'POLLYDB'
			schema_name:  sequence.schema
			entity_name:  sequence.name
		}
		current_value: sequence.current_value
		start_value:   sequence.start_value
		pending:       sequence.pending
		increment_by:  sequence.increment_by
		cycle:         sequence.cycle
		has_min_value: sequence.has_min_value
		min_value:     sequence.min_value
		has_max_value: sequence.has_max_value
		max_value:     sequence.max_value
	}
}

fn (backend PollyBackend) sequences(schema string) ![]vsql.Sequence {
	if snapshot := backend.shared_snapshot {
		return snapshot.sequences.filter(it.name.schema_name == schema)
	}
	if !backend.active {
		if mut database := backend.local {
			return database.begin(backend.branch)!.sql_sequences()!.filter(it.schema == schema).map(sql_sequence(it))
		}
	}
	sequences := if backend.active {
		if backend.read_only { backend.db.sql_sequences()! } else { backend.tx.sql_sequences()! }
	} else {
		mut guard := backend.acquire_storage()!
		defer {
			release_storage(mut guard)
		}
		mut db := storage.open_database(backend.root_dir, backend.default_branch)!
		defer {
			db.close_without_checkpoint()
		}
		db.sql_sequences()!
	}
	return sequences.filter(it.schema == schema).map(sql_sequence(it))
}

fn (mut backend PollyBackend) create_sequence(sequence vsql.Sequence) ! {
	backend.tx.stage_create_sql_sequence(storage_sequence(sequence)) or {
		code := if err.code() == int(storage.SQLSequenceError.duplicate) {
			'42P07'
		} else {
			'22023'
		}
		return error_with_code(err.msg(), vsql.sqlstate_to_int(code))
	}
}

fn (mut backend PollyBackend) sequence_for_alter(name vsql.Identifier) !vsql.Sequence {
	sequence := backend.tx.prepare_sql_sequence_alter(name.schema_name, name.entity_name) or {
		return sequence_access_error(err)
	}
	return sql_sequence(sequence)
}

fn (mut backend PollyBackend) alter_sequence(sequence vsql.Sequence) ! {
	backend.tx.stage_alter_sql_sequence(storage_sequence(sequence)) or {
		return error_with_code(err.msg(), vsql.sqlstate_to_int('22023'))
	}
}

fn (mut backend PollyBackend) drop_sequence(name vsql.Identifier) ! {
	backend.tx.stage_drop_sql_sequence(name.schema_name, name.entity_name) or {
		return sequence_access_error(err)
	}
}

fn (mut backend PollyBackend) next_sequence_value(name vsql.Identifier) !i64 {
	backend.connection.authorize_access(vsql.SqlAccess{ level: .writer, head: .direct, operation: 'sequence_next' })!

	if backend.branch_change != none {
		return branch_transaction_error()
	}
	backend.sequence_used = true
	if name.schema_name !in backend.schema_names()! {
		return error_with_code('invalid schema name: ${name.schema_name}', vsql.sqlstate_to_int('3F000'))
	}
	if mut repository := backend.s3_repository {
		if backend.read_only {
			return backend.read_session.next_s3_sequence_value(mut repository, name.schema_name,
				name.entity_name) or { return s3_sql_error(sequence_access_error(err)) }
		}
		return backend.tx.next_s3_sequence_value(mut repository, name.schema_name,
			name.entity_name) or { return s3_sql_error(sequence_access_error(err)) }
	}
	if backend.read_only {
		return backend.read_session.next_sql_sequence_value(name.schema_name, name.entity_name) or {
			return sequence_access_error(err)
		}
	}
	return backend.tx.next_sql_sequence_value(name.schema_name, name.entity_name) or {
		return sequence_access_error(err)
	}
}

fn sequence_access_error(err IError) IError {
	return match err.code() {
		int(storage.SQLSequenceError.limit_exceeded) {
			error_with_code(err.msg(), vsql.sqlstate_to_int('2200H'))
		}
		int(storage.SQLSequenceError.missing) {
			error_with_code(err.msg(), vsql.sqlstate_to_int('42P01'))
		}
		else { err }
	}
}
