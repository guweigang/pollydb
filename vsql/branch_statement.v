module vsql

import time

pub enum BranchAction {
	create
	create_at_commit
	merge
	switch_branch
	rename
	drop
	reset
	revert_commit
	pick_commit
	amend_commit
	create_tag
	drop_tag
	create_remote
	drop_remote
	push_branch
	pull_branch
	checkpoint
	checkpoint_data
	rebuild_indexes
	refresh_indexes
	create_from_tag
	rebase_branch
	import_catalog
}

pub enum BranchConflictStrategy {
	reject
	source
	target
	per_key
}

pub struct BranchChange {
pub:
	source        string
	target        string
	action        BranchAction
	strategy      BranchConflictStrategy
	source_commit string
	target_commit string
	argument      string
	peer          string
	local_remote  bool
	catalog_review bool
}

pub type BranchChangeHandler = fn (BranchChange) !

struct BranchStatement {
	change        BranchChange
	source_commit BranchCommit
	target_commit BranchCommit
	argument      BranchCommit
}

struct BranchCommit {
	literal    string
	parameter  string
	empty_head bool
}

pub fn (mut conn Connection) set_branch_change_handler(handler BranchChangeHandler) {
	conn.branch_change_handler = handler
}

fn branch_name(token Token) !string {
	if token.token != token_literal_identifier {
		return sqlstate_42601('expected a branch name')
	}
	raw := (token.sym.v as IdentifierChain).identifier
	if raw.starts_with('"') {
		return raw[1..raw.len - 1].replace('""', '"')
	}
	return raw.to_lower()
}

fn parse_branch_commit(tokens []Token, offset int) !(BranchCommit, int) {
	if offset < tokens.len && tokens[offset].token == token_literal_string {
		value := (tokens[offset].sym.v as &Value).string_value()
		return BranchCommit{ literal: value }, offset + 1
	}
	if offset + 1 < tokens.len && tokens[offset].token == token_operator_colon
		&& tokens[offset + 1].token == token_literal_identifier {
		name := (tokens[offset + 1].sym.v as IdentifierChain).identifier
		return BranchCommit{ parameter: name }, offset + 2
	}
	return sqlstate_42601('expected a quoted commit ID or a parameter')
}

fn parse_branch_statement(tokens []Token, command int) !BranchStatement {
	match command {
		token_create {
			if tokens.len < 3 || tokens[1].token != token_from {
				return sqlstate_42601('expected CREATE BRANCH name FROM branch or FROM COMMIT commit')
			}
			target := branch_name(tokens[0])!
			if tokens.len == 3 {
				return BranchStatement{
					change: BranchChange{ target: target, source: branch_name(tokens[2])! }
				}
			}
			if tokens[2].token == token_commit {
				cid, end := parse_branch_commit(tokens, 3)!
				if end == tokens.len {
					return BranchStatement{
						change:        BranchChange{ target: target, action: .create_at_commit }
						source_commit: cid
					}
				}
			}
			if tokens.len == 4 && database_keyword(tokens[2], 'TAG') {
				return BranchStatement{
					change: BranchChange{ target: target, source: branch_name(tokens[3])!, action: .create_from_tag }
				}
			}
			return sqlstate_42601('expected CREATE BRANCH name FROM branch or FROM COMMIT commit')
		}
		token_alter {
			return parse_alter_branch(tokens)
		}
		token_merge {
			return parse_merge_branch(tokens)
		}
		else {
			if tokens.len != 1 {
				return sqlstate_42601('expected a single branch name')
			}
			return BranchStatement{
				change: BranchChange{
					target: branch_name(tokens[0])!
					action: if command == token_drop { .drop } else { .switch_branch }
				}
			}
		}
	}
}

fn parse_alter_branch(tokens []Token) !BranchStatement {
	if tokens.len == 4 && tokens[1].token == token_rename && tokens[2].token == token_to {
		return BranchStatement{
			change: BranchChange{ source: branch_name(tokens[0])!, target: branch_name(tokens[3])!, action: .rename }
		}
	}
	if tokens.len >= 7 && database_keyword(tokens[1], 'RESET') && tokens[2].token == token_to
		&& tokens[3].token == token_commit {
		cid, offset := parse_branch_commit(tokens, 4)!
		if offset < tokens.len && database_keyword(tokens[offset], 'EXPECT') {
			expected, end := if offset + 2 == tokens.len && tokens[offset + 1].token == token_null {
				BranchCommit{ empty_head: true }, tokens.len
			} else {
				parse_branch_commit(tokens, offset + 1)!
			}
			if end == tokens.len {
				return BranchStatement{
					change:        BranchChange{ target: branch_name(tokens[0])!, action: .reset }
					source_commit: cid
					target_commit: expected
				}
			}
		}
	}
	return sqlstate_42601('expected ALTER BRANCH name RENAME TO name or RESET TO COMMIT commit EXPECT commit')
}

fn parse_merge_branch(tokens []Token) !BranchStatement {
	syntax := 'expected MERGE BRANCH source INTO target EXPECT SOURCE commit TARGET commit'
	if tokens.len < 8 || tokens[1].token != token_into || !database_keyword(tokens[3], 'EXPECT')
		|| tokens[4].token != token_source {
		return sqlstate_42601(syntax)
	}
	source_commit, offset := parse_branch_commit(tokens, 5)!
	if offset >= tokens.len || tokens[offset].token != token_target {
		return sqlstate_42601(syntax)
	}
	target_commit, end := parse_branch_commit(tokens, offset + 1)!
	mut strategy := BranchConflictStrategy.reject
	mut choices := BranchCommit{}
	if end != tokens.len {
		if tokens.len < end + 4 || tokens[end].token != token_on
			|| tokens[end + 1].token != token_conflict || !database_keyword(tokens[end + 2], 'USE') {
			return sqlstate_42601('expected ON CONFLICT USE SOURCE, TARGET or PER_KEY')
		}
		if database_keyword(tokens[end + 3], 'PER_KEY') {
			value, last := parse_branch_commit(tokens, end + 4)!
			if last != tokens.len { return sqlstate_42601('expected conflict choices') }
			strategy = .per_key
			choices = value
		} else {
			if tokens.len != end + 4 { return sqlstate_42601('unexpected conflict arguments') }
			strategy = match tokens[end + 3].token {
				token_source { .source }
				token_target { .target }
				else { return sqlstate_42601('expected SOURCE, TARGET or PER_KEY conflict strategy') }
			}
		}
	}
	return BranchStatement{
		change:        BranchChange{
			source:   branch_name(tokens[0])!
			target:   branch_name(tokens[2])!
			action:   .merge
			strategy: strategy
		}
		argument: choices
		source_commit: source_commit
		target_commit: target_commit
	}
}

fn (commit BranchCommit) text(params map[string]Value) !string {
	if commit.parameter != '' {
		value := params[commit.parameter] or {
			return error_with_code('missing string parameter', sqlstate_to_int('07001'))
		}
		if value.is_null || !value.typ.uses_string() {
			return error_with_code('expected a non-NULL string', sqlstate_to_int('22023'))
		}
		return value.string_value()
	}
	return commit.literal
}

fn (commit BranchCommit) resolve(params map[string]Value) !string {
	if commit.empty_head {
		return ''
	}
	cid := commit.text(params)!.to_lower()
	if cid.len != 64 || cid.bytes().any(!((it >= `0` && it <= `9`) || (it >= `a` && it <= `f`))) {
		return error_with_code('expected full 64-character hexadecimal commit IDs', sqlstate_to_int('22023'))
	}
	return cid
}

fn (stmt BranchStatement) execute(conn &Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	handler := conn.branch_change_handler or {
		return error_with_code('branch statements require the pollytree engine', sqlstate_to_int('0A000'))
	}
	t := start_timer()
	action := stmt.change.action
	source := if action in [.merge, .reset, .create_at_commit, .revert_commit, .pick_commit,
		.create_tag, .rebase_branch] {
		stmt.source_commit.resolve(params)!
	} else {
		''
	}
	target := if action in [.merge, .reset, .revert_commit, .pick_commit, .amend_commit,
		.rebase_branch] {
		stmt.target_commit.resolve(params)!
	} else {
		''
	}
	handler(BranchChange{ ...stmt.change, source_commit: source, target_commit: target, argument: stmt.argument.text(params)! })!
	tag := match action {
		.create, .create_at_commit, .create_from_tag { 'CREATE BRANCH' }
		.merge { 'MERGE BRANCH' }
		.switch_branch { 'SWITCH BRANCH' }
		.rename, .reset { 'ALTER BRANCH' }
		.drop { 'DROP BRANCH' }
		.revert_commit { 'REVERT COMMIT' }
		.pick_commit { 'CHERRY PICK COMMIT' }
		.amend_commit { 'AMEND COMMIT' }
		.rebase_branch { 'REBASE BRANCH' }
		.import_catalog { 'IMPORT REPOSITORY CATALOG' }
		.create_tag { 'CREATE TAG' }
		.drop_tag { 'DROP TAG' }
		.create_remote { 'CREATE REMOTE' }
		.drop_remote { 'DROP REMOTE' }
		.push_branch { 'PUSH BRANCH' }
		.pull_branch { 'PULL BRANCH' }
		.checkpoint, .checkpoint_data { 'CHECKPOINT REPOSITORY' }
		.rebuild_indexes { 'REBUILD REPOSITORY INDEXES' }
		.refresh_indexes { 'REFRESH REPOSITORY INDEXES' }
	}
	return new_result_msg(tag, elapsed_parse, t.elapsed())
}
