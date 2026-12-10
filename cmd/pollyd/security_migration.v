module main

import crypto.sha256
import pollyhub
import pollymeta
import rand
import time

fn import_legacy_governance(registry pollymeta.Registry, database_name string) ! {
	database := hub_database(registry, database_name)!
	if database.engine != 'pollytree' {
		return error('legacy governance requires a PollyTree repository')
	}
	legacy := pollyhub.load_governance(database.location)!
	if legacy.tokens.len + legacy.memberships.len + legacy.policies.len + legacy.branch_policies.len == 0 {
		return error('this repository has no legacy access configuration')
	}
	default_branch := detect_default_branch(database.location)
	expiration := time.utc().add_days(30).unix()
	registry.update_security(fn [database, legacy, default_branch, expiration] (mut state pollyhub.SecurityState) ! {
		if state.users.len == 0 {
			return error('initialize a Meta system administrator before importing governance')
		}
		if state.migrations[database.id] {
			return error('legacy governance was already imported for this database')
		}
		mut actors := map[string]pollyhub.User{}
		for index, token in legacy.tokens {
			user := legacy_account(mut state, mut actors, database.id, token.actor)!
			for _, saved in state.tokens {
				if saved.digest == token.token_hash && saved.user_id != user.id {
					return error('legacy token already belongs to a different Meta user')
				}
			}
			name := 'legacy_${index + 1}'
			state.tokens['${user.id}:${name}'] = pollyhub.AccessToken{
				user_id: user.id
				name:    name
				digest:  token.token_hash
				expires: expiration
			}
			if token.global_admin {
				state.grant(database.id, user.id, .admin)
			}
		}
		for grant in legacy.memberships {
			if !legacy_scope(grant.repo_name, database) { continue }
			user := legacy_account(mut state, mut actors, database.id, grant.actor)!
			if !legacy_admin(legacy, grant.actor) {
				state.grant(database.id, user.id, grant.role)
			}
		}
		existing_modes := state.branch_modes(database.id)
		for policy in legacy.policies {
			if legacy_scope(policy.repo_name, database) && default_branch !in existing_modes {
				state.set_write_mode(database.id, default_branch,
					legacy_mode(policy.allow_push_to_default, policy.require_auto_merge))
			}
		}
		for policy in legacy.branch_policies {
			if legacy_scope(policy.repo_name, database) && policy.branch_name !in existing_modes {
				state.set_write_mode(database.id, policy.branch_name, legacy_mode(policy.allow_push, policy.require_auto_merge))
			}
		}
		state.migrations[database.id] = true
	})!
	audit_hub(registry, 'local bootstrap', database.id, '', 'import_legacy_governance', 'local', true)!
}

fn legacy_account(mut state pollyhub.SecurityState, mut actors map[string]pollyhub.User, database_id string, actor string) !pollyhub.User {
	if user := actors[actor] {
		return user
	}
	name := if pollymeta.valid_database_name(actor) && actor !in state.users {
		actor
	} else {
		'legacy_' + sha256.sum('${database_id}:${actor}'.bytes()).hex()[..32]
	}
	if name in state.users {
		return error('legacy identity conflicts with an existing Meta account')
	}
	user := pollyhub.User{ id: rand.uuid_v4(), name: name, login: true }
	state.users[name] = user
	actors[actor] = user
	return user
}

fn legacy_admin(legacy pollyhub.GovernanceFile, actor string) bool {
	return legacy.tokens.any(it.actor == actor && it.global_admin)
}

fn legacy_scope(name string, database pollymeta.Database) bool {
	return name in ['', '.', database.name, database.connection_name]
}

fn legacy_mode(allow_push bool, require_merge bool) pollyhub.WriteMode {
	if !allow_push {
		return .read_only
	}
	return if require_merge { .merge_only } else { .open }
}
