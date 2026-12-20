module main

import os
import pollyhub

fn test_admin_branch_is_scoped_and_respects_repository_policies() ! {
	old := os.getenv('POLLYD_ADMIN_BRANCH')
	defer { os.setenv('POLLYD_ADMIN_BRANCH', old, true) }
	os.setenv('POLLYD_ADMIN_BRANCH', 'main', true)
	mut state := pollyhub.SecurityState{}
	state.users['member'] = pollyhub.User{ id: 'a', name: 'member', login: true }
	state.grant('db', 'a', .writer)
	authorize_branch_head(state, 'member', 'db', 'main', .observe)!
	authorize_branch_head(state, 'member', 'db', 'work', .direct)!
	for operation in [pollyhub.HeadAccess.direct, .merge] {
		authorize_branch_head(state, 'member', 'db', 'main', operation) or { continue }
		assert false
	}
	state.grant('db', 'a', .admin)
	authorize_branch_head(state, 'member', 'db', 'main', .direct)!
	authorize_branch_head(state, 'member', 'db', 'main', .merge)!
	state.set_write_mode('db', 'main', .read_only)
	authorize_branch_head(state, 'member', 'db', 'main', .direct) or { return }
	assert false
}
