module pollymeta

import json2
import os
import pollyhub
import storage
import time
import vsql

fn test_legacy_meta_preserves_ids_and_enforces_relational_constraints() ! {
	root := os.join_path(os.temp_dir(),
		'polly-meta-legacy-${os.getpid()}-${time.utc().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	registry := Registry{ root: root }
	database_id := 'original-database-id'
	user_id := 'original-user-id'
	event_id := 'original-event-id'
	digest := pollyhub.hash_token('original-bearer')
	expires := i64(4070908800)
	mut legacy := storage.PersistentDatabase.init(root, registry_branch)!
	legacy.register_table(meta_table(database_table, 'id',
		['id', 'engine', 'location', 'default_branch', 'state'], ['created_at'])!)!
	for table in legacy_security_tables {
		legacy.register_table(meta_table(table, 'id', ['id', 'data'], [])!)!
	}
	mut database := storage.TypedRowData.new()
	database.set('id', database_id)
	database.set('engine', 'file')
	database.set('location', os.join_path(root, 'preserved.pollydb'))
	database.set('default_branch', '')
	database.set('state', 'open')
	database.set('created_at', i64(123))
	mut state := pollyhub.SecurityState{}
	state.users['existing'] = pollyhub.User{
		id:       user_id
		name:     'existing'
		login:    true
		sysadmin: true
		verifier: 'original-verifier'
	}
	state.grant(database_id, user_id, .writer)
	state.set_write_mode(database_id, 'main', .merge_only)
	state.tokens['${user_id}:old'] = pollyhub.AccessToken{
		user_id: user_id
		name:    'old'
		digest:  digest
		expires: expires
	}
	state.migrations[database_id] = true
	event := pollyhub.SecurityAudit{
		timestamp:   456
		user:        'existing'
		database_id: database_id
		branch:      'main'
		operation:   'connect'
		protocol:    'postgres'
		allowed:     true
	}
	mut writes := storage.TypedWriteSet.new()
	writes.put(database_table, database_id.bytes(), database)
	for table, payload in {
		users_table:       json2.encode(state.users)
		memberships_table: json2.encode(state.memberships)
		tokens_table:      json2.encode(state.tokens)
		policies_table:    json2.encode(state.policies)
		migrations_table:  json2.encode(state.migrations)
	} {
		put_legacy_meta_row(mut writes, table, 'state', payload)
	}
	put_legacy_meta_row(mut writes, audit_table, event_id, json2.encode(event))
	legacy.apply_typed_write_set(registry_branch, writes, storage.ChunkConfig.default(),
		meta_commit('write legacy fixture'))!
	legacy.close()!

	upgraded := registry.read_security()!
	assert upgraded.users['existing'].id == user_id
	assert upgraded.users['existing'].verifier == 'original-verifier'
	assert upgraded.users['existing'].pg_oid == first_dynamic_oid
	assert upgraded.memberships == state.memberships
	assert upgraded.policies == state.policies
	assert upgraded.tokens['${user_id}:old'].digest == digest
	assert upgraded.tokens['${user_id}:old'].expires == expires
	assert upgraded.migrations == state.migrations
	assert registry.security_audit(database_id, 1)! == [event]
	assert registry.databases()![0].id == database_id
	assert registry.databases()![0].owner_user_id == system_user_id

	mut db := registry.open_store()!
	session := db.open_session(registry_branch)!
	audit := session.get_row(mut db, audit_table, event_id.bytes())!.data
	assert audit.get('user_id')! == storage.ColumnValue(user_id)
	assert audit.get('database_id')! == storage.ColumnValue(database_id)
	assert db.table_spec(tokens_table)!.table.column('token_digest')!.typ == .bytes_
	assert !db.table_spec(users_table)!.table.has_column('data')
	assert !db.table_spec(audit_table)!.table.has_column('data')
	for parent, child in {
		users_table:    passwords_table
		database_table: memberships_table
	} {
		assert session.sql_constraints(child).any(it.referenced_table == parent)
	}
	db.close_without_checkpoint()

	mut rejected := false
	registry.update_security(fn [user_id] (mut next pollyhub.SecurityState) ! {
		next.grant('missing-database-id', user_id, .reader)
	}) or {
		assert err.code() == vsql.sqlstate_to_int('23503'), err.msg()
		rejected = true
	}
	assert rejected
	assert registry.read_security()!.memberships == state.memberships
	assert registry.read_security()!.users['existing'].pg_oid == first_dynamic_oid

	mut daemon := Registry{ root: root }
	mut lease := daemon.lock_daemon()!
	defer { daemon.unlock_daemon(mut lease) }
	mut returned := daemon.read_security()!
	returned.users.delete('existing')
	assert 'existing' in daemon.read_security()!.users
	registry.update_security(fn (mut next pollyhub.SecurityState) ! {
		user := next.users['existing']
		next.users['existing'] = pollyhub.User{ ...user, verifier: 'updated-verifier' }
	})!
	assert daemon.read_security()!.users['existing'].verifier == 'updated-verifier'

	new_audit := pollyhub.SecurityAudit{ ...event, timestamp: 789, operation: 'read' }
	daemon.audit_security(new_audit)!
	assert daemon.read_security()!.users['existing'].verifier == 'updated-verifier'
	registry.audit_security(pollyhub.SecurityAudit{ ...new_audit, database_id: 'missing-database-id' }) or {
		assert err.code() == vsql.sqlstate_to_int('23503'), err.msg()
		assert registry.security_audit(database_id, 10)! == [new_audit, event]
		assert registry.security_audit('missing-database-id', 10)!.len == 0
		return
	}
	assert false, 'audit insert accepted a nonexistent database'
}

fn put_legacy_meta_row(mut writes storage.TypedWriteSet, table string, id string, payload string) {
	mut row := storage.TypedRowData.new()
	row.set('id', id)
	row.set('data', payload)
	writes.put(table, id.bytes(), row)
}
