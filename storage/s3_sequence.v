module storage

import time

const s3_publication_attempts = 64

pub fn (mut session TransactionSession) next_s3_sequence_value(mut remote S3MountedRepository, schema string, name string) !i64 {
	if sequence_key(schema, name) in session.staged_sql_sequences {
		return session.next_sql_sequence_value(schema, name)
	}
	definition := session.sql_sequence(schema, name)!
	value, counter := remote.advance_sequence(definition)!
	atomic_write_bytes(sequence_counter_path(session.root_dir, definition.storage_id), counter)!
	return value
}

pub fn (session DatabaseSession) next_s3_sequence_value(mut remote S3MountedRepository, schema string, name string) !i64 {
	sequence := session.sql_sequences[sequence_key(schema, name)] or {
		return error_with_code('SQL sequence does not exist: ${schema}.${name}', int(SQLSequenceError.missing))
	}
	value, _ := remote.advance_sequence(sequence)!
	return value
}

pub fn (session TransactionSession) sql_sequence_counter_checks() map[string][]u8 {
	return session.sequence_counter_checks
}

fn (mut remote S3MountedRepository) advance_sequence(expected SQLSequence) !(i64, []u8) {
	key := sequence_key(expected.schema, expected.name)
	mut catalog_digest := ''
	mut index_digest := ''
	mut definition := SQLSequence{}
	mut index := S3SeedIndex{}
	for attempt in 0 .. s3_publication_attempts {
		head := remote.publisher.read_snapshot(mut remote.store, none)!
		manifest := head.manifest
		if manifest.catalog != catalog_digest {
			data := remote.publisher.read_object(mut remote.store, manifest.catalog)!
			_, _, _, metadata := catalog_from_data(data)!
			definition = metadata.sql_sequences[key] or { SQLSequence{} }
			catalog_digest = manifest.catalog
		}
		if definition.storage_id != expected.storage_id {
			return error_with_code('SQL sequence changed during the transaction', 40001)
		}
		if manifest.object_index != index_digest && expected.storage_id !in manifest.sequences {
			index = remote.read_seed_index(head)!
			index_digest = manifest.object_index
		}
		current := remote.read_sequence(head, index, expected.storage_id)!
		value, next := advance_sequence_counter(definition, current)!
		digest := remote.publisher.upload_object(mut remote.store, next)!
		mut sequences := manifest.sequences.clone()
		sequences[expected.storage_id] = digest
		remote.publisher.publish(mut remote.store, head, S3RepositoryUpdate{
			default_branch: manifest.default_branch
			branches:       manifest.branches
			catalog:        manifest.catalog
			object_index:   manifest.object_index
			sequences:      sequences
		}) or {
			if err.code() != 40001 {
				return err
			}
			s3_sequence_conflict_delay(attempt)
			continue
		}
		return value, next
	}
	return error_with_code('S3 sequence changed too often while advancing', 40001)
}

fn (mut remote S3MountedRepository) read_sequence(head S3RepositorySnapshot, index S3SeedIndex, id string) ![]u8 {
	path := 'sequence-counters/${id}'
	mut digest := head.manifest.sequences[id] or { '' }
	if digest == '' {
		for file in index.files {
			if file.path != path {
				continue
			}
			if file.size != 16 || file.parts.len != 1 {
				return error('invalid S3 SQL sequence counter for ${id}')
			}
			digest = file.parts[0]
			break
		}
	}
	if digest == '' {
		return []
	}
	data := remote.publisher.read_object(mut remote.store, digest)!
	if data.len != 16 {
		return error('invalid S3 SQL sequence counter for ${id}')
	}
	return data
}

fn s3_sequence_conflict_delay(attempt int) {
	// Bound network retries independently from ambiguous commit resolution.
	if attempt < 10 {
		time.sleep((attempt + 1) * time.millisecond)
	} else {
		time.sleep(10 * time.millisecond)
	}
}
