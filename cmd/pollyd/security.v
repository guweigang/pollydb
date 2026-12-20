module main

import net
import sync
import os
import pollyhub
import pollymeta
import pollypg
import rand
import storage
import time
import vsql

struct HubSession {
	registry pollymeta.Registry
	user     pollyhub.User
	database ?pollymeta.Database
	aliases map[string]pollymeta.Database
}

fn bootstrap_sysadmin(registry pollymeta.Registry, name string, password string) ! {
	mut guard := registry.lock_security_setup()!
	defer { guard.release() }
	if !pollymeta.valid_database_name(name) {
		return error('invalid username')
	}
	verifier := pollypg.password_verifier(password)!
	registry.update_security(fn [name, verifier] (mut state pollyhub.SecurityState) ! {
		if state.users.len != 0 {
			return error('PollyHub already has accounts')
		}
		state.users[name] = pollyhub.User{
			id:       rand.uuid_v4()
			name:     name
			verifier: verifier
			login:    true
			sysadmin: true
		}
	})!
}

fn hub_password_verifier(registry pollymeta.Registry, name string) !string {
	state := registry.read_security()!
	user := state.active_user(name) or {
		audit_hub(registry, name, '', '', 'login', 'pg', false)!
		return error_with_code('password authentication failed', vsql.sqlstate_to_int('28P01'))
	}
	if user.verifier == '' {
		return error_with_code('password authentication failed', vsql.sqlstate_to_int('28P01'))
	}
	return user.verifier
}

fn audit_hub(registry pollymeta.Registry, name string, database_id string, branch string, action string, protocol string, allowed bool) ! {
	persist_hub_audit(registry, [pollyhub.SecurityAudit{
		timestamp:   time.utc().unix_nano()
		user:        name
		database_id: database_id
		branch:      branch
		operation:   action
		protocol:    protocol
		allowed:     allowed
	}])!
}

fn persist_hub_audit(registry pollymeta.Registry, events []pollyhub.SecurityAudit) ! {
	registry.audit_security_batch(events) or {
		eprintln('pollyd: could not persist authorization audit event: ${err}')
		return error_with_code('could not persist authorization audit event', vsql.sqlstate_to_int('58030'))
	}
}

fn hub_permission_error(err IError) IError {
	if err.code() != 0 {
		return err
	}
	return error_with_code(err.msg(), vsql.sqlstate_to_int('42501'))
}

fn (session HubSession) authorize_pg(request vsql.SqlAccess) ! {
	state := session.registry.read_security()!
	database_id := if database := session.database { database.id } else { '' }
	session.check_pg(state, request, database_id) or {
		audit_hub(session.registry, session.user.name, database_id, request.branch, request.operation, 'pg', false)!
		return hub_permission_error(err)
	}
}

fn (session HubSession) check_pg(state pollyhub.SecurityState, request vsql.SqlAccess, database_id string) ! {
	caller := state.active_user(session.user.name)!
	if caller.id != session.user.id {
		return error('invalid session identity')
	}
	if request.level == .sysadmin {
		if !caller.sysadmin {
			return error('system administrator privileges are required')
		}
		return
	}
	if database_id == '' {
		return
	}
	if entry := session.database {
		if session.registry.is_managed_bucket(entry) || session.registry.is_managed_database(entry) {
			entries := session.registry.connectable_databases()!
			current := entries[entry.connection_name] or { return error('bucket is archived') }
			if current.id != entry.id {
				return error('bucket is archived')
			}
		}
	}
	role := match request.level {
		.reader { pollyhub.RepoRole.reader }
		.writer { pollyhub.RepoRole.writer }
		else { pollyhub.RepoRole.admin }
	}
	state.authorize(caller, database_id, role)!
	head := match request.head {
		.observe { pollyhub.HeadAccess.observe }
		.direct { pollyhub.HeadAccess.direct }
		.merge { pollyhub.HeadAccess.merge }
	}
	authorize_branch_head(state, caller.name, database_id, request.branch, head)!
}

// Optional administrator-only branch for collaborative deployments. Existing
// repository policies still apply, including read-only and merge-only modes.
fn authorize_branch_head(state pollyhub.SecurityState, actor string, database_id string, branch string, access pollyhub.HeadAccess) ! {
	if access != .observe && branch != '' && branch == os.getenv('POLLYD_ADMIN_BRANCH') {
		state.authorize(state.active_user(actor)!, database_id, .admin)!
	}
	state.authorize_head(database_id, branch, access)!
}

fn configure_hub_session(mut connection vsql.Connection, session HubSession) {
	database_id := if entry := session.database { entry.id } else { '' }
	connection.set_access_handler(fn [session, database_id] (request vsql.SqlAccess) ! {
		state := session.registry.read_security()!
		session.check_pg(state, request, database_id) or { return hub_permission_error(err) }
	})
	connection.set_access_batch_result_handler(fn [session, database_id] (outcomes []vsql.SqlAccessOutcome) ! {
		events := outcomes.map(pollyhub.SecurityAudit{
			timestamp:   it.timestamp
			user:        session.user.name
			database_id: database_id
			branch:      it.access.branch
			operation:   it.access.operation
			protocol:    'pg'
			allowed:     it.allowed
		})
		persist_hub_audit(session.registry, events)!
	})
	connection.set_peer_access_handler(fn [session] (name string, request vsql.SqlAccess) ! {
		entry := hub_database(session.registry, name)!
		peer := HubSession{ ...session, database: entry }
		peer.authorize_pg(request)!
	})

	connection.set_security_handler(fn [session] (command vsql.SecurityCommand) ![]vsql.BackendRow {
		return session.execute(command)
	})
}

fn (session HubSession) resolve_database(name string) !pollymeta.Database {
	if entry := session.aliases[name] {
		return entry
	}
	return hub_database(session.registry, name)
}

fn hub_database(registry pollymeta.Registry, name string) !pollymeta.Database {
	for entry in registry.databases()! {
		if entry.connection_name == name {
			return entry
		}
	}
	return error_with_code('unknown database: ${name}', vsql.sqlstate_to_int('3D000'))
}

fn (session HubSession) execute(command vsql.SecurityCommand) ![]vsql.BackendRow {
	state := session.registry.read_security()!
	caller := state.active_user(session.user.name) or { return hub_permission_error(err) }
	if caller.id != session.user.id {
		return error_with_code('invalid session identity', vsql.sqlstate_to_int('42501'))
	}
	if command.action in [.grants, .tokens, .audit] {
		return session.query_security(state, caller, command) or { return hub_permission_error(err) }
	}
	database_id := if command.action == .branch_mode {
		entry := session.database or { return error('branch policy requires a PollyTree database') }
		if entry.engine != 'pollytree' {
			return error('branch policy requires a PollyTree database')
		}
		path := os.join_path(entry.location, '.pollydb', 'repo.meta')
		repo := storage.Repository.open_published(path)!
		repo.branch(command.name)!
		entry.id
	} else {
		if entry := session.database {
			if command.action !in [.create_token, .revoke_token]
				&& (command.action !in [.restore_owner, .restore_grant] || command.database != entry.connection_name) {
				return error_with_code('use the postgres management connection', vsql.sqlstate_to_int('42501'))
			}
		}
		if command.database != '' {
			session.resolve_database(command.database)!.id
		} else {
			''
		}
	}
	session.check_management(state, caller, database_id, command) or {
		audit_hub(session.registry, caller.name, database_id, '', command.action.str(), 'pg', false)!
		return hub_permission_error(err)
	}
	if command.action == .restore_owner {
		session.registry.restore_database_owner(database_id, command.name, caller.id, caller.name) or {
			audit_hub(session.registry, caller.name, database_id, '', command.action.str(), 'pg', false)!
			return hub_permission_error(err)
		}
		audit_hub(session.registry, caller.name, database_id, '', command.action.str(), 'pg', true)!
		return []
	}
	verifier := if command.action in [.create_user, .password] {
		pollypg.password_verifier(command.value) or {
			return error_with_code(err.msg(), vsql.sqlstate_to_int('22023'))
		}
	} else {
		''
	}
	mut reply := &HubReply{}
	session.registry.update_security(fn [session, caller, command, database_id, verifier, mut reply] (mut next pollyhub.SecurityState) ! {
		session.check_management(next, caller, database_id, command)!
		reply.token = apply_hub_command(mut next, caller, database_id, command, verifier)!
	}) or {
		audit_hub(session.registry, caller.name, database_id, '', command.action.str(), 'pg', false)!
		return hub_permission_error(err)
	}
	audit_hub(session.registry, caller.name, database_id,
		if command.action == .branch_mode { command.name } else { '' }, command.action.str(), 'pg', true)!
	if command.action == .create_token {
		return [vsql.BackendRow{
			values: {
				'TOKEN': vsql.new_varchar_value(reply.token)
			}
		}]
	}
	return []
}

@[heap]
struct HubReply {
mut:
	token string
}

fn (session HubSession) check_management(state pollyhub.SecurityState, caller pollyhub.User, database_id string, command vsql.SecurityCommand) ! {
	user := state.active_user(caller.name)!
	if user.id != caller.id {
		return error('invalid session identity')
	}
	match command.action {
		.grant, .revoke, .branch_mode { state.authorize(user, database_id, .admin)! }
		.create_token, .revoke_token {
			// Check again inside the security update, including for pooled sessions.
			if entry := session.database {
				state.authorize(caller, entry.id, .reader)!
			}
		}
		.password {
			if user.name != command.name && !user.sysadmin {
				return error('system administrator privileges are required')
			}
		}
		else {
			if !user.sysadmin {
				return error('system administrator privileges are required')
			}
		}
	}
}

fn apply_hub_command(mut state pollyhub.SecurityState, caller pollyhub.User, database_id string, command vsql.SecurityCommand, verifier string) !string {
	match command.action {
		.create_role {
			if !pollymeta.valid_database_name(command.name) {
				return error('invalid role name')
			}
			if existing := state.users[command.name] {
				if existing.id == caller.id {
					return ''
				}
				return error_with_code('role already exists', vsql.sqlstate_to_int('42710'))
			}
			state.users[command.name] = pollyhub.User{ id: rand.uuid_v4(), name: command.name }
		}
		.create_user {
			if !pollymeta.valid_database_name(command.name) {
				return error('invalid username')
			}
			if command.name in state.users {
				return error('user already exists')
			}
			state.users[command.name] = pollyhub.User{
				id:       rand.uuid_v4()
				name:     command.name
				verifier: verifier
				login:    true
			}
		}
		.create_token {
			expires := time.parse_rfc3339(command.value)!
			return state.issue_token(caller, command.name, expires.unix())
		}
		.revoke_token { state.revoke_token(caller, command.name)! }
		.branch_mode {
			mode := match command.value {
				'open' { pollyhub.WriteMode.open }
				'merge_only' { pollyhub.WriteMode.merge_only }
				'read_only' { pollyhub.WriteMode.read_only }
				else { return error('expected write mode open, merge_only, or read_only') }
			}
			state.set_write_mode(database_id, command.name, mode)
		}
		.grant, .revoke, .restore_grant {
			user := state.users[command.name] or { return error('unknown user') }
			role := match command.role {
				'reader' { pollyhub.RepoRole.reader }
				'writer' { pollyhub.RepoRole.writer }
				else { pollyhub.RepoRole.admin }
			}
			if command.action != .revoke {
				state.grant(database_id, user.id, role)
			} else {
				state.revoke(database_id, user.id, role)!
			}
		}
		else {
			mut user := state.users[command.name] or { return error('unknown user') }
			match command.action {
				.password { user.verifier = verifier }
				.restore_role {
					user.login = command.login
					user.sysadmin = command.sysadmin
				}
				.enable_user, .disable_user { user.login = command.action == .enable_user }
				.grant_sysadmin, .revoke_sysadmin {
					user.sysadmin = command.action == .grant_sysadmin
				}
				else { return error('unknown authorization action') }
			}
			state.users[command.name] = user
		}
	}
	return ''
}

fn (session HubSession) query_security(state pollyhub.SecurityState, caller pollyhub.User, command vsql.SecurityCommand) ![]vsql.BackendRow {
	mut rows := []vsql.BackendRow{}
	if command.action == .tokens {
		for _, token in state.tokens {
			if token.user_id == caller.id {
				rows << vsql.BackendRow{
					key:    token.name.bytes()
					values: {
						'TOKEN_NAME': vsql.new_varchar_value(token.name)
						'EXPIRES_AT': vsql.new_bigint_value(token.expires)
						'REVOKED':    vsql.new_boolean_value(token.revoked)
					}
				}
			}
		}
		return rows
	}
	database := session.resolve_database(command.database)!
	if command.action == .audit {
		state.authorize(caller, database.id, .admin)!
		for item in session.registry.security_audit(database.id, command.limit)! {
			rows << vsql.BackendRow{
				values: {
					'USER_NAME':   vsql.new_varchar_value(item.user)
					'DATABASE_ID': vsql.new_varchar_value(item.database_id)
					'BRANCH_NAME': vsql.new_varchar_value(item.branch)
					'OPERATION':   vsql.new_varchar_value(item.operation)
					'PROTOCOL':    vsql.new_varchar_value(item.protocol)
					'ALLOWED':     vsql.new_boolean_value(item.allowed)
					'OCCURRED_AT': vsql.new_bigint_value(item.timestamp)
				}
			}
		}
		return rows
	}
	show_all := hub_can_manage(state, caller, database.id)
	for _, grant in state.memberships {
		if grant.database_id != database.id || (!show_all && grant.user_id != caller.id) {
			continue
		}
		for _, user in state.users {
			if user.id == grant.user_id {
				rows << vsql.BackendRow{
					key:    user.name.bytes()
					values: {
						'USER_NAME':     vsql.new_varchar_value(user.name)
						'DATABASE_NAME': vsql.new_varchar_value(command.database)
						'ROLE':          vsql.new_varchar_value(grant.role.str())
					}
				}
				break
			}
		}
	}
	return rows
}

fn hub_can_manage(state pollyhub.SecurityState, user pollyhub.User, database_id string) bool {
	state.authorize(user, database_id, .admin) or { return false }
	return true
}

fn serve_hub_pg(mut listener net.TcpListener, registry pollymeta.Registry, factory pollypg.PgAuthenticatedSessionFactory, gates ...&sync.RwMutex) ! {
	pollypg.serve_pg_authenticated(mut listener, factory, fn [registry] (name string) !string {
		return hub_password_verifier(registry, name)
	}, fn [registry] (name string) {
		audit_hub(registry, name, '', '', 'login', 'pg', false) or {}
	}, ...gates)!
}
