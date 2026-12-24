module vsql

fn is_repository_statement(tokens []Token) bool {
	if tokens.len < 2 {
		return false
	}
	if tokens[0].token in [token_create, token_drop] {
		return database_keyword(tokens[1], 'TAG') || database_keyword(tokens[1], 'REMOTE')
	}
	return database_keyword(tokens[0], 'REVERT') || database_keyword(tokens[0], 'CHERRY')
		|| database_keyword(tokens[0], 'REBASE') || database_keyword(tokens[0], 'AMEND') || database_keyword(tokens[0], 'CHECKPOINT')
		|| database_keyword(tokens[0], 'REBUILD') || database_keyword(tokens[0], 'REFRESH')
		|| database_keyword(tokens[0], 'IMPORT') || database_keyword(tokens[0], 'PUSH') || database_keyword(tokens[0], 'PULL')
}

fn parse_repository_statement(tokens []Token) !BranchStatement {
	if tokens[0].token in [token_create, token_drop] {
		return parse_repository_definition(tokens)!
	}
	if database_keyword(tokens[0], 'PUSH') || database_keyword(tokens[0], 'PULL') {
		return parse_repository_transfer(tokens)!
	}
	if database_keyword(tokens[0], 'IMPORT') && database_keyword(tokens[1], 'REPOSITORY') {
		if tokens.len >= 4 && tokens[2].token == token_catalog {
			catalog, end := parse_branch_commit(tokens, 3)!
			if end == tokens.len {
				return BranchStatement{ change: BranchChange{ action: .import_catalog }, argument: catalog }
			}
		}
		return sqlstate_42601('expected IMPORT REPOSITORY CATALOG followed by a base64 string')
	}
	if database_keyword(tokens[1], 'REPOSITORY') {
		return parse_repository_maintenance(tokens)!
	}
	if database_keyword(tokens[0], 'REBASE') {
		return parse_rebase_branch(tokens)!
	}
	if database_keyword(tokens[0], 'AMEND') {
		return parse_amend_commit(tokens)!
	}
	revert := database_keyword(tokens[0], 'REVERT')
	start := if revert { 1 } else { 2 }
	syntax := 'expected REVERT COMMIT id EXPECT head or CHERRY PICK COMMIT id EXPECT head'
	if tokens.len <= start || tokens[start].token != token_commit
		|| (!revert && (!database_keyword(tokens[0], 'CHERRY') || !database_keyword(tokens[1], 'PICK'))) {
		return sqlstate_42601(syntax)
	}
	cid, offset := parse_branch_commit(tokens, start + 1)!
	if offset >= tokens.len || !database_keyword(tokens[offset], 'EXPECT') {
		return sqlstate_42601(syntax)
	}
	head, end := parse_branch_commit(tokens, offset + 1)!
	if end != tokens.len {
		return sqlstate_42601(syntax)
	}
	return BranchStatement{
		change:        BranchChange{ action: if revert { .revert_commit } else { .pick_commit } }
		source_commit: cid
		target_commit: head
	}
}

fn parse_amend_commit(tokens []Token) !BranchStatement {
	syntax := 'expected AMEND COMMIT EXPECT head MESSAGE text'
	if tokens.len < 6 || tokens[1].token != token_commit || !database_keyword(tokens[2], 'EXPECT') {
		return sqlstate_42601(syntax)
	}
	head, offset := parse_branch_commit(tokens, 3)!
	if offset >= tokens.len || !database_keyword(tokens[offset], 'MESSAGE') {
		return sqlstate_42601(syntax)
	}
	message, end := parse_branch_commit(tokens, offset + 1)!
	if end != tokens.len {
		return sqlstate_42601(syntax)
	}
	return BranchStatement{
		change:        BranchChange{ action: .amend_commit }
		target_commit: head
		argument:      message
	}
}

fn parse_repository_definition(tokens []Token) !BranchStatement {
	tag := database_keyword(tokens[1], 'TAG')
	if tokens.len < 3 {
		return sqlstate_42601('expected a tag or remote name')
	}
	name := branch_name(tokens[2])!
	if tokens[0].token == token_drop {
		if tokens.len != 3 {
			return sqlstate_42601('expected DROP TAG name or DROP REMOTE name')
		}
		return BranchStatement{
			change: BranchChange{ target: name, action: if tag { .drop_tag } else { .drop_remote } }
		}
	}
	if tag {
		if tokens.len < 6 || tokens[3].token != token_from || tokens[4].token != token_commit {
			return sqlstate_42601('expected CREATE TAG name FROM COMMIT id')
		}
		cid, end := parse_branch_commit(tokens, 5)!
		if end != tokens.len {
			return sqlstate_42601('expected a single commit ID')
		}
		return BranchStatement{
			change:        BranchChange{ target: name, action: .create_tag }
			source_commit: cid
		}
	}
	syntax := 'expected CREATE REMOTE name TO DATABASE database or TO URL url [REPOSITORY name]'
	if tokens.len < 5 || tokens[3].token != token_to {
		return sqlstate_42601(syntax)
	}
	if database_keyword(tokens[4], 'DATABASE') && tokens.len == 6 {
		return BranchStatement{
			change: BranchChange{ target: name, source: branch_name(tokens[5])!, action: .create_remote, local_remote: true }
		}
	}
	if !database_keyword(tokens[4], 'URL') {
		return sqlstate_42601(syntax)
	}
	url, end := parse_branch_commit(tokens, 5)!
	mut repository := ''
	if end != tokens.len {
		if end + 2 != tokens.len || !database_keyword(tokens[end], 'REPOSITORY') {
			return sqlstate_42601(syntax)
		}
		repository = branch_name(tokens[end + 1])!
	}
	return BranchStatement{
		change:   BranchChange{ target: name, source: repository, action: .create_remote }
		argument: url
	}
}

fn parse_repository_transfer(tokens []Token) !BranchStatement {
	push := database_keyword(tokens[0], 'PUSH')
	syntax := 'expected PUSH BRANCH branch TO remote or PULL BRANCH branch FROM remote, with optional BRANCH peer and WITH TOKEN value or WITH CATALOG review'
	direction := if push { token_to } else { token_from }
	if tokens.len < 5 || !database_keyword(tokens[1], 'BRANCH') || tokens[3].token != direction {
		return sqlstate_42601(syntax)
	}
	local := branch_name(tokens[2])!
	remote := branch_name(tokens[4])!
	mut peer := local
	mut index := 5
	if index + 2 <= tokens.len && database_keyword(tokens[index], 'BRANCH') {
		peer = branch_name(tokens[index + 1])!
		index += 2
	}
	mut token := BranchCommit{}
	mut catalog_review := false
	if index != tokens.len {
		if index + 2 >= tokens.len || tokens[index].token != token_with || (!database_keyword(tokens[index + 1], 'TOKEN') && tokens[index + 1].token != token_catalog) {
			return sqlstate_42601(syntax)
		}
		value, end := parse_branch_commit(tokens, index + 2)!
		if end != tokens.len {
			return sqlstate_42601(syntax)
		}
		token = value
		catalog_review = tokens[index + 1].token == token_catalog
	}
	return BranchStatement{
		change:   BranchChange{
			source: local
			target: remote
			peer:   peer
			catalog_review: catalog_review
			action: if push { .push_branch } else { .pull_branch }
		}
		argument: token
	}
}

fn parse_repository_maintenance(tokens []Token) !BranchStatement {
	if database_keyword(tokens[0], 'CHECKPOINT') {
		if tokens.len == 2 || (tokens.len == 3 && tokens[2].token == token_full) {
			return BranchStatement{ change: BranchChange{ action: .checkpoint } }
		}
		if tokens.len == 4 && tokens[2].token == token_data && tokens[3].token == token_only {
			return BranchStatement{ change: BranchChange{ action: .checkpoint_data } }
		}
	}
	if tokens.len == 3 && database_keyword(tokens[2], 'INDEXES') {
		if database_keyword(tokens[0], 'REBUILD') {
			return BranchStatement{ change: BranchChange{ action: .rebuild_indexes } }
		}
		if database_keyword(tokens[0], 'REFRESH') {
			return BranchStatement{ change: BranchChange{ action: .refresh_indexes } }
		}
	}
	return sqlstate_42601('expected CHECKPOINT REPOSITORY, REBUILD REPOSITORY INDEXES, or REFRESH REPOSITORY INDEXES')
}

fn parse_rebase_branch(tokens []Token) !BranchStatement {
	syntax := 'expected REBASE BRANCH branch ONTO base EXPECT SOURCE head TARGET head'
	if tokens.len < 10 || !database_keyword(tokens[1], 'BRANCH') || !database_keyword(tokens[3], 'ONTO')
		|| !database_keyword(tokens[5], 'EXPECT') || tokens[6].token != token_source {
		return sqlstate_42601(syntax)
	}
	source, offset := parse_branch_commit(tokens, 7)!
	if offset >= tokens.len || tokens[offset].token != token_target {
		return sqlstate_42601(syntax)
	}
	target, end := parse_branch_commit(tokens, offset + 1)!
	if end != tokens.len {
		return sqlstate_42601(syntax)
	}
	return BranchStatement{
		change:        BranchChange{ action: .rebase_branch, source: branch_name(tokens[2])!, target: branch_name(tokens[4])! }
		source_commit: source
		target_commit: target
	}
}
