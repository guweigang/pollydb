module storage

import crypto.rand
import encoding.binary
import os

pub enum SQLSequenceError {
	limit_exceeded = -10001
	duplicate      = -10002
	missing        = -10003
}

pub struct SQLSequence {
	storage_id string
pub:
	schema string
	name   string
pub mut:
	current_value i64
	start_value   ?i64
	pending       bool
	increment_by  i64
	cycle         bool
	has_min_value bool
	min_value     i64
	has_max_value bool
	max_value     i64
}

fn sequence_key(schema string, name string) string {
	return '${schema.len}:${schema}${name}'
}

fn (sequence SQLSequence) next_value() !i64 {
	mut value := sequence.current_value
	if !sequence.pending {
		overflow := (sequence.increment_by > 0 && value > max_i64 - sequence.increment_by)
			|| (sequence.increment_by < 0 && value < min_i64 - sequence.increment_by)
		if !overflow {
			value += sequence.increment_by
		}
		if overflow || (sequence.has_min_value && value < sequence.min_value)
			|| (sequence.has_max_value && value > sequence.max_value) {
			if !sequence.cycle {
				return error_with_code('sequence generator limit exceeded: ${sequence.schema}.${sequence.name}', int(SQLSequenceError.limit_exceeded))
			}
			value = if sequence.increment_by > 0 && sequence.has_min_value {
				sequence.min_value
			} else if sequence.increment_by < 0 && sequence.has_max_value {
				sequence.max_value
			} else {
				i64(1)
			}
		}
	}
	if (sequence.has_min_value && value < sequence.min_value)
		|| (sequence.has_max_value && value > sequence.max_value) {
		return error_with_code('sequence generator limit exceeded: ${sequence.schema}.${sequence.name}', int(SQLSequenceError.limit_exceeded))
	}
	return value
}

fn (sequence SQLSequence) validate() ! {
	if sequence.schema == '' || sequence.name == '' || sequence.increment_by == 0
		|| (sequence.has_min_value && sequence.has_max_value && sequence.min_value > sequence.max_value)
		|| (sequence.pending && sequence.has_min_value && sequence.current_value < sequence.min_value)
		|| (sequence.pending && sequence.has_max_value && sequence.current_value > sequence.max_value) {
		return error('invalid SQL sequence definition: ${sequence.schema}.${sequence.name}')
	}
}

fn sequence_counter_path(root_dir string, id string) string {
	return os.join_path(repository_layout_dir(root_dir), 'sequence-counters', id)
}

fn read_sequence_counter(root_dir string, id string) ![]u8 {
	path := sequence_counter_path(root_dir, id)
	if !os.exists(path) {
		return []
	}
	bytes := os.read_bytes(path)!
	if bytes.len != 16 {
		return error('invalid SQL sequence counter: ${id}')
	}
	return bytes
}

fn (sequence SQLSequence) with_sequence_counter(bytes []u8) SQLSequence {
	if bytes.len == 0 {
		return sequence
	}
	return SQLSequence{
		...sequence
		current_value: i64(binary.big_endian_u64(bytes[8..]))
		pending:       false
	}
}

fn append_sql_sequence(mut out []u8, sequence SQLSequence) {
	database_append_field(mut out, sequence.schema.bytes())
	database_append_field(mut out, sequence.name.bytes())
	database_append_field(mut out, sequence.storage_id.bytes())
	for value in [sequence.current_value, sequence.increment_by, sequence.min_value,
		sequence.max_value, sequence.start_value or { sequence.current_value }] {
		mut field := []u8{len: 8}
		binary.big_endian_put_u64(mut field, u64(value))
		out << field
	}
	for flag in [sequence.pending, sequence.cycle, sequence.has_min_value, sequence.has_max_value] {
		database_append_u8(mut out, if flag { u8(1) } else { u8(0) })
	}
}

fn (mut reader DatabaseCatalogReader) read_sql_sequence(has_start_value bool) !SQLSequence {
	schema := reader.read_field()!.bytestr()
	name := reader.read_field()!.bytestr()
	id := reader.read_field()!.bytestr()
	if id.len != 32 || id.bytes().any(it !in '0123456789abcdef'.bytes()) {
		return error('invalid storage ID for SQL sequence ${schema}.${name}')
	}
	fields := if has_start_value { 5 } else { 4 }
	if reader.cursor + fields * 8 > reader.data.len {
		return error('truncated SQL sequence definition')
	}
	mut values := []i64{cap: fields}
	for _ in 0 .. fields {
		values << i64(binary.big_endian_u64(reader.data[reader.cursor..reader.cursor + 8]))
		reader.cursor += 8
	}
	sequence := SQLSequence{
		schema:        schema
		name:          name
		storage_id:    id
		current_value: values[0]
		start_value:   if has_start_value { values[4] } else { values[0] }
		increment_by:  values[1]
		min_value:     values[2]
		max_value:     values[3]
		pending:       reader.read_u8()! == 1
		cycle:         reader.read_u8()! == 1
		has_min_value: reader.read_u8()! == 1
		has_max_value: reader.read_u8()! == 1
	}
	sequence.validate()!
	return sequence
}

// sql_sequence_definitions returns the definitions without reading runtime counters.
pub fn (session DatabaseSession) sql_sequence_definitions() []SQLSequence {
	return session.sql_sequences.values()
}

pub fn (session TransactionSession) sql_sequence_definitions() []SQLSequence {
	return session.sql_sequences.values()
}

pub fn (database PersistentDatabase) sql_sequences() ![]SQLSequence {
	mut sequences := []SQLSequence{cap: database.catalog_metadata.sql_sequences.len}
	for _, sequence in database.catalog_metadata.sql_sequences {
		sequences << sequence.with_sequence_counter(read_sequence_counter(database.root_dir,
			sequence.storage_id)!)
	}
	return sequences
}

pub fn (session TransactionSession) sql_sequences() ![]SQLSequence {
	mut sequences := []SQLSequence{cap: session.sql_sequences.len}
	for key, sequence in session.sql_sequences {
		sequences << if key in session.staged_sql_sequences {
			sequence
		} else {
			sequence.with_sequence_counter(session.read_sql_sequence_counter(sequence.storage_id)!)
		}
	}
	return sequences
}

fn (session TransactionSession) sql_sequence(schema string, name string) !SQLSequence {
	return session.sql_sequences[sequence_key(schema, name)] or {
		error_with_code('SQL sequence does not exist: ${schema}.${name}', int(SQLSequenceError.missing))
	}
}

pub fn (mut session TransactionSession) stage_create_sql_sequence(sequence SQLSequence) ! {
	if sequence_key(sequence.schema, sequence.name) in session.sql_sequences {
		return error_with_code('duplicate SQL sequence: ${sequence.schema}.${sequence.name}', int(SQLSequenceError.duplicate))
	}
	session.stage_sql_sequence(sequence)!
}

pub fn (mut session TransactionSession) stage_alter_sql_sequence(sequence SQLSequence) ! {
	current := session.sql_sequence(sequence.schema, sequence.name)!
	if sequence_key(current.schema, current.name) !in session.staged_sql_sequences
		&& current.storage_id !in session.sequence_counter_checks {
		return error('SQL sequence must be read before altering its definition')
	}
	session.stage_sql_sequence(sequence)!
}

fn (mut session TransactionSession) stage_sql_sequence(sequence SQLSequence) ! {
	sequence.validate()!
	if sequence.schema != default_sql_schema && sequence.schema !in session.sql_schemas {
		return error('unknown SQL schema: ${sequence.schema}')
	}
	key := sequence_key(sequence.schema, sequence.name)
	id := rand.bytes(16)!.hex()
	session.sql_sequences[key] = SQLSequence{
		...sequence
		storage_id:  id
		start_value: sequence.start_value or { sequence.current_value }
	}
	session.staged_sql_sequences[key] = true
	session.sql_sequences_dirty = true
}

pub fn (mut session TransactionSession) prepare_sql_sequence_alter(schema string, name string) !SQLSequence {
	sequence := session.sql_sequence(schema, name)!
	if sequence_key(schema, name) in session.staged_sql_sequences {
		return sequence
	}
	bytes := session.read_sql_sequence_counter(sequence.storage_id)!
	session.sequence_counter_checks[sequence.storage_id] = bytes
	return sequence.with_sequence_counter(bytes)
}

pub fn (mut session TransactionSession) stage_drop_sql_sequence(schema string, name string) ! {
	session.sql_sequence(schema, name)!
	key := sequence_key(schema, name)
	session.sql_sequences.delete(key)
	session.staged_sql_sequences.delete(key)
	session.sql_sequences_dirty = true
}

pub fn (mut session TransactionSession) next_sql_sequence_value(schema string, name string) !i64 {
	mut sequence := session.sql_sequence(schema, name)!
	key := sequence_key(schema, name)
	if key in session.staged_sql_sequences {
		sequence.current_value = sequence.next_value()!
		sequence.pending = false
		session.sql_sequences[key] = sequence
		return sequence.current_value
	}

	if mut database := session.memory_database {
		return database.next_sequence(sequence)
	}
	return advance_committed_sql_sequence(session.root_dir, session.catalog_revision, sequence)
}

fn (session TransactionSession) read_sql_sequence_counter(id string) ![]u8 {
	if database := session.memory_database {
		return database.counter(id)
	}
	return read_sequence_counter(session.root_dir, id)
}

pub fn (session DatabaseSession) next_sql_sequence_value(schema string, name string) !i64 {
	sequence := session.sql_sequences[sequence_key(schema, name)] or {
		return error_with_code('SQL sequence does not exist: ${schema}.${name}', int(SQLSequenceError.missing))
	}
	return advance_committed_sql_sequence(session.root_dir, session.catalog_revision, sequence)
}

fn advance_committed_sql_sequence(root_dir string, catalog_revision []u8, sequence SQLSequence) !i64 {
	key := sequence_key(sequence.schema, sequence.name)
	mut guard := acquire_repository_io(root_dir)!
	defer {
		release_repository_io(mut guard)
	}
	replay_checkpoint_journal(root_dir)!
	current_catalog := read_catalog_snapshot(root_dir)!
	if current_catalog != catalog_revision {
		_, _, _, metadata := catalog_from_data(current_catalog)!
		actual := metadata.sql_sequences[key] or { SQLSequence{} }
		if actual.storage_id != sequence.storage_id {
			return error_with_code('40001: SQL sequence changed during the transaction', 40001)
		}
	}
	value, next := advance_sequence_counter(sequence, read_sequence_counter(root_dir,
		sequence.storage_id)!)!
	atomic_write_bytes(sequence_counter_path(root_dir, sequence.storage_id), next)!
	return value
}

fn advance_sequence_counter(sequence SQLSequence, bytes []u8) !(i64, []u8) {
	value := sequence.with_sequence_counter(bytes).next_value()!
	revision := if bytes.len == 0 { u64(0) } else { binary.big_endian_u64(bytes) }
	if revision == max_u64 {
		return error('SQL sequence counter revision overflow')
	}
	mut next := []u8{len: 8, cap: 16}
	binary.big_endian_put_u64(mut next, revision + 1)
	mut value_bytes := []u8{len: 8}
	binary.big_endian_put_u64(mut value_bytes, u64(value))
	next << value_bytes
	return value, next
}
