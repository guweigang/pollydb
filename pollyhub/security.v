module pollyhub

import crypto.rand
import time

pub struct User {
pub mut:
	id       string
	pg_oid   i64
	name     string
	verifier string
	login    bool
	sysadmin bool
}

pub struct Membership {
pub:
	user_id     string
	database_id string
	role        RepoRole
}

pub struct AccessToken {
pub mut:
	user_id string
	name    string
	digest  string
	expires i64
	revoked bool
}

pub enum WriteMode {
	open
	merge_only
	read_only
}

pub enum HeadAccess {
	observe
	direct
	merge
}

pub struct SecurityState {
pub mut:
	users       map[string]User
	memberships map[string]Membership
	tokens      map[string]AccessToken
	policies    map[string]WriteMode
	migrations  map[string]bool
}

pub struct SecurityAudit {
pub:
	timestamp   i64
	user        string
	database_id string
	branch      string
	operation   string
	protocol    string
	allowed     bool
}

pub fn (state SecurityState) active_user(name string) !User {
	user := state.users[name] or { return error('invalid credentials') }
	if !user.login {
		return error('account disabled')
	}
	return user
}

pub fn (state SecurityState) authenticate_token(token string) !User {
	if token == '' {
		return error('invalid credentials')
	}
	digest := hash_token(token)
	for _, item in state.tokens {
		if item.digest == digest && !item.revoked && item.expires > time.utc().unix() {
			for name, user in state.users {
				if user.id == item.user_id {
					return state.active_user(name)
				}
			}
		}
	}
	return error('invalid credentials')
}

pub fn (state SecurityState) authorize(user User, database_id string, role RepoRole) ! {
	actual := state.active_user(user.name)!
	if actual.id != user.id {
		return error('invalid identity')
	}
	if actual.sysadmin {
		return
	}
	membership := state.memberships[membership_key(database_id, user.id)] or {
		return error('database access denied')
	}
	if !role_allows(membership.role, role) {
		return error('insufficient database privilege')
	}
}

pub fn (state SecurityState) authorize_head(database_id string, branch string, access HeadAccess) ! {
	if access == .observe {
		return
	}
	mode := state.policies[membership_key(database_id, branch)] or { WriteMode.open }
	if mode == .read_only || (mode == .merge_only && access != .merge) {
		return error('branch "${branch}" has write mode ${mode}')
	}
}

fn membership_key(database_id string, user_id string) string {
	return '${database_id}:${user_id}'
}

pub fn (mut state SecurityState) grant(database_id string, user_id string, role RepoRole) {
	state.memberships[membership_key(database_id, user_id)] = Membership{
		user_id:     user_id
		database_id: database_id
		role:        role
	}
}

pub fn (mut state SecurityState) revoke(database_id string, user_id string, role RepoRole) ! {
	key := membership_key(database_id, user_id)
	current := state.memberships[key] or { return error('role is not granted') }
	if current.role != role {
		return error('role is not granted')
	}
	state.memberships.delete(key)
}

pub fn (mut state SecurityState) set_write_mode(database_id string, branch string, mode WriteMode) {
	state.policies[membership_key(database_id, branch)] = mode
}

pub fn (mut state SecurityState) issue_token(user User, name string, expires i64) !string {
	if expires <= time.utc().unix() {
		return error('token expiration must be in the future')
	}
	key := membership_key(user.id, name)
	if previous := state.tokens[key] {
		if !previous.revoked && previous.expires > time.utc().unix() {
			return error('token name already exists')
		}
	}
	secret := 'pt_' + rand.bytes(32)!.hex()
	state.tokens[key] = AccessToken{
		user_id: user.id
		name:    name
		digest:  hash_token(secret)
		expires: expires
	}
	return secret
}

pub fn (mut state SecurityState) revoke_token(user User, name string) ! {
	key := membership_key(user.id, name)
	mut token := state.tokens[key] or { return error('unknown token') }
	token.revoked = true
	state.tokens[key] = token
}

pub fn (state SecurityState) branch_modes(database_id string) map[string]WriteMode {
	prefix := database_id + ':'
	mut modes := map[string]WriteMode{}
	for key, mode in state.policies {
		if key.starts_with(prefix) {
			modes[key[prefix.len..]] = mode
		}
	}
	return modes
}
