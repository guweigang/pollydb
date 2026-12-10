module pollymeta

import json2
import pollyhub
import storage
import time
import vsql

const system_user_id = 'polly-system-role'
const system_user_name = 'polly.system'
const system_database_id = 'polly-system-postgres'
const first_dynamic_oid = i64(16384)
const max_catalog_oid = i64(4294967295)
const users_table = 'pollyhub_users'
const passwords_table = 'pollyhub_passwords'
const memberships_table = 'pollyhub_memberships'
const tokens_table = 'pollyhub_tokens'
const policies_table = 'pollyhub_branch_policies'
const migrations_table = 'pollyhub_migrations'
const audit_table = 'pollyhub_audit'
const legacy_security_tables = [users_table, memberships_table, tokens_table, policies_table,
	migrations_table, audit_table]

fn meta_schema_table(name string, key []string, columns []storage.ColumnDef) !storage.TypedTableSpec {
	return storage.TypedTableSpec.new(storage.TableDef.new(name, columns, key)!, [])
}

fn meta_text(name string) storage.ColumnDef {
	return storage.ColumnDef.new(name, .string_, false) or { panic(err) }
}

fn meta_number(name string) storage.ColumnDef {
	return storage.ColumnDef.new(name, .i64_, false) or { panic(err) }
}

fn meta_flag(name string) storage.ColumnDef {
	return storage.ColumnDef.new(name, .bool_, false) or { panic(err) }
}

fn meta_timestamp(name string, nullable bool) !storage.ColumnDef {
	return storage.ColumnDef.new(name, .string_, nullable)!.with_sql_temporal(.timestamp_with_time_zone, 6)
}

fn relational_meta_tables() ![]storage.TypedTableSpec {
	mut specs := []storage.TypedTableSpec{}
	specs << meta_schema_table(database_table, ['id'], [
		meta_text('id'),
		meta_text('engine'),
		meta_text('location'),
		meta_text('default_branch'),
		meta_text('state'),
		meta_number('created_at'),
		meta_number('pg_oid'),
		meta_text('owner_user_id'),
		meta_flag('is_system'),
	])!
	specs << meta_schema_table(users_table, ['user_id'], [
		meta_text('user_id'),
		meta_number('pg_oid'),
		meta_text('user_name'),
		meta_flag('login_enabled'),
		meta_flag('is_sysadmin'),
	])!
	specs << meta_schema_table(passwords_table, ['user_id'], [
		meta_text('user_id'),
		meta_text('scram_verifier'),
	])!
	specs << meta_schema_table(memberships_table, ['database_id', 'user_id'], [
		meta_text('database_id'),
		meta_text('user_id'),
		meta_text('role'),
	])!
	specs << meta_schema_table(tokens_table, ['user_id', 'token_name'], [
		meta_text('user_id'),
		meta_text('token_name'),
		storage.ColumnDef.new('token_digest', .bytes_, false)!,
		meta_timestamp('expires_at', false)!,
		meta_flag('revoked'),
	])!
	specs << meta_schema_table(policies_table, ['database_id', 'branch_name'], [
		meta_text('database_id'),
		meta_text('branch_name'),
		meta_text('write_mode'),
	])!
	specs << meta_schema_table(migrations_table, ['database_id'], [
		meta_text('database_id'),
		meta_timestamp('imported_at', true)!,
	])!
	specs << meta_schema_table(audit_table, ['event_id'], [
		meta_text('event_id'),
		meta_number('occurred_at_ns'),
		storage.ColumnDef.new('user_id', .string_, true)!,
		meta_text('actor_name'),
		storage.ColumnDef.new('database_id', .string_, true)!,
		storage.ColumnDef.new('branch_name', .string_, true)!,
		meta_text('operation'),
		meta_text('protocol'),
		meta_flag('allowed'),
	])!
	return specs
}

fn stage_meta_constraints(mut tx storage.TransactionSession) ! {
	stage_meta_check(mut tx, memberships_table, 'memberships_role_check',
		"ROLE = 'reader' OR ROLE = 'writer' OR ROLE = 'admin'")!
	stage_meta_check(mut tx, policies_table, 'policies_write_mode_check',
		"WRITE_MODE = 'open' OR WRITE_MODE = 'merge_only' OR WRITE_MODE = 'read_only'")!
	for table in [users_table, database_table] {
		stage_meta_check(mut tx, table, '${table}_pg_oid_range',
			'PG_OID > 0 AND PG_OID <= 4294967295')!
	}

	tx.stage_sql_constraints(users_table, [
		storage.SQLConstraint{ name: 'users_pg_oid_unique', columns: ['pg_oid'] },
		storage.SQLConstraint{ name: 'users_user_name_unique', columns: ['user_name'] },
	])!
	tx.stage_sql_constraints(database_table, [
		storage.SQLConstraint{ name: 'databases_pg_oid_unique', columns: ['pg_oid'] },
		meta_fk('databases_owner_fk', 'owner_user_id', users_table, 'user_id'),
	])!
	for table in [passwords_table, memberships_table, tokens_table, audit_table] {
		tx.stage_sql_constraints(table, [meta_fk('${table}_user_fk', 'user_id', users_table, 'user_id')])!
	}
	for table in [names_table, memberships_table, policies_table, migrations_table, audit_table,
		heads_table, change_table] {
		column := if table == names_table { 'id' } else { 'database_id' }
		tx.stage_sql_constraints(table, [meta_fk('${table}_database_fk', column, database_table, 'id')])!
	}
	tx.stage_sql_constraints(tokens_table, [
		storage.SQLConstraint{ name: 'tokens_digest_unique', columns: ['token_digest'] },
	])!
}

fn stage_meta_check(mut tx storage.TransactionSession, table string, name string, expression string) ! {
	spec := tx.table_spec(table)!
	qualifier := vsql.Identifier{ entity_name: table.to_upper() }
	constraint := storage.new_sql_check(spec.table, name, expression,
		spec.table.columns.map(it.name.to_upper()), qualifier)!
	tx.stage_sql_constraints(table, [constraint])!
}

fn meta_fk(name string, column string, parent string, key string) storage.SQLConstraint {
	return storage.SQLConstraint{
		name:               name
		columns:            [column]
		referenced_table:   parent
		referenced_columns: [key]
	}
}

fn migrate_meta_catalog(mut db storage.PersistentDatabase) ! {
	spec := db.table_spec(database_table)!
	if spec.table.has_column('pg_oid') {
		return
	}
	session := db.open_session(registry_branch)!
	mut legacy_rows := map[string][]storage.TypedSchemaRow{}
	mut replaced_tables := [database_table]
	for name in legacy_security_tables { replaced_tables << name }
	for name in replaced_tables {
		if db.has_table(name) {
			legacy_rows[name] = session.scan_table(mut db, name, 0)!
		}
	}
	mut state := decode_legacy_security(legacy_rows)!
	mut user_names := state.users.keys()
	user_names.sort()
	for i, name in user_names {
		state.users[name] = pollyhub.User{ ...state.users[name], pg_oid: first_dynamic_oid + i64(i) }
	}
	mut databases := []Database{}
	for row in legacy_rows[database_table] {
		databases << legacy_database_from_row(row.data)!
	}
	databases.sort(a.id < b.id)
	mut database_ids := map[string]bool{}
	mut writes := storage.TypedWriteSet.new()
	for i, entry in databases {
		database_ids[entry.id] = true
		upgraded := Database{ ...entry, pg_oid: first_dynamic_oid + i64(i), owner_user_id: system_user_id }
		writes.put(database_table, entry.id.bytes(), upgraded.row())
	}
	system_database := Database{
		id:             system_database_id
		pg_oid:         5
		owner_user_id:  system_user_id
		is_system:      true
		engine:         'memory'
		default_branch: registry_branch
		state:          'open'
		created_at:     time.utc().unix_nano()
	}
	writes.put(database_table, system_database.id.bytes(), system_database.row())
	system_user := pollyhub.User{ id: system_user_id, name: system_user_name, pg_oid: 10 }
	writes.put(users_table, system_user.id.bytes(), user_row(system_user))
	mut binding := storage.TypedRowData.new()
	binding.set('id', system_database.id)
	binding.set('name', maintenance_database)
	mut sentinel := storage.TypedWriteSet.new()
	sentinel.put(names_table, system_database.id.bytes(), binding)
	for table, rows in security_state_rows(state, map[string]string{})! {
		for key, row in rows {
			writes.put(table, key.bytes(), row)
		}
	}
	for audit in legacy_rows[audit_table] {
		event := json2.decode[pollyhub.SecurityAudit](audit.data.get('data')! as string)!
		id := audit.data.get('id')! as string
		user_id := if user := state.users[event.user] { user.id } else { '' }
		database_id := if event.database_id in database_ids { event.database_id } else { '' }
		writes.put(audit_table, id.bytes(), audit_row(id, event, user_id, database_id))
	}
	cfg := storage.ChunkConfig.default()
	mut tx := session.begin_working_set(mut db)!
	// Keep a live row while removing the obsolete physical namespaces.
	tx.apply_write_set(sentinel, cfg)!
	mut purge := storage.TypedWriteSet.new()
	for name, rows in legacy_rows {
		for row in rows {
			purge.delete(name, row.primary_key)
		}
	}
	if purge.len() > 0 {
		tx.apply_write_set(purge, cfg)!
	}
	for name in legacy_rows.keys() {
		tx.stage_drop_table(db, name)!
	}
	for table in relational_meta_tables()! {
		tx.stage_table(table)!
	}
	tx.apply_write_set(writes, cfg)!
	stage_meta_constraints(mut tx)!
	tx.commit(mut db, meta_commit('migrate Meta to relational catalogs'))!
}

fn decode_legacy_security(rows map[string][]storage.TypedSchemaRow) !pollyhub.SecurityState {
	mut content := []string{}
	for table in legacy_security_tables[..5] {
		records := rows[table]
		content << if records.len > 0 { records[0].data.get('data')! as string } else { '{}' }
	}
	return pollyhub.SecurityState{
		users:       json2.decode[map[string]pollyhub.User](content[0])!
		memberships: json2.decode[map[string]pollyhub.Membership](content[1])!
		tokens:      json2.decode[map[string]pollyhub.AccessToken](content[2])!
		policies:    json2.decode[map[string]pollyhub.WriteMode](content[3])!
		migrations:  json2.decode[map[string]bool](content[4])!
	}
}

fn next_database_oid(mut db storage.PersistentDatabase) !i64 {
	return next_meta_oid(mut db, database_table)
}

fn next_meta_oid(mut db storage.PersistentDatabase, table string) !i64 {
	session := db.open_session(registry_branch)!
	mut oid := first_dynamic_oid
	for row in session.scan_table(mut db, table, 0)! {
		current := row.data.get('pg_oid')! as i64
		if current >= oid {
			oid = current + 1
		}
	}
	if oid > max_catalog_oid {
		return error('PostgreSQL catalog OID space is exhausted')
	}
	return oid
}
