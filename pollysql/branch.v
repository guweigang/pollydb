module pollysql

import pollyhub
import storage
import time
import vsql

fn branch_transaction_error() IError {
	return error_with_code('a branch statement requires its own write transaction',
		vsql.sqlstate_to_int('25001'))
}

fn (backend PollyBackend) check_branch_write_permission() ! {
	if backend.managed_authorization {
		return
	}
	governance := pollyhub.load_governance(backend.root_dir)!
	if governance.tokens.len > 0 || governance.memberships.len > 0
		|| governance.policies.len > 0 || governance.branch_policies.len > 0 {
		return error_with_code('branch writes on governed repositories require an authenticated repository API',
			vsql.sqlstate_to_int('42501'))
	}
}

fn (mut backend PollyBackend) switch_branch(name string) ! {
	backend.refresh_s3_snapshot()!
	// A switch validates only the published branch. BEGIN will pin its own
	// snapshot, even when another session advances the branch in between.
	mut db := if backend.s3_repository != none {
		storage.PersistentDatabase.open_published(backend.root_dir, backend.default_branch)!
	} else {
		storage.PersistentDatabase.open_catalog_snapshot(backend.root_dir, backend.default_branch)!
	}
	defer {
		db.close_without_checkpoint()
	}
	branch_lookup(mut db, name)!
	backend.branch = name
}

fn branch_lookup(mut db storage.PersistentDatabase, name string) !storage.Branch {
	return db.branch(name) or {
		return error_with_code(err.msg(), vsql.sqlstate_to_int('42704'))
	}
}

fn (mut backend PollyBackend) stage_branch_change(change vsql.BranchChange) ! {
	if change.action == .switch_branch {
		return backend.switch_branch(change.target)
	}
	if backend.s3_repository != none && change.action in [.push_branch, .pull_branch] {
		return error_with_code('external branch synchronization is not supported for S3 databases yet',
			vsql.sqlstate_to_int('0A000'))
	}
	if backend.branch_change != none || backend.tx.has_changes() || backend.sequence_used {
		return branch_transaction_error()
	}
	backend.check_branch_write_permission()!
	if change.action in [.create, .create_at_commit, .create_from_tag, .rename] {
		if !storage.valid_branch_name(change.target) {
			return error_with_code('invalid branch name: ${change.target}', vsql.sqlstate_to_int('22023'))
		}
		if backend.db.has_branch(change.target) {
			return error_with_code('branch already exists: ${change.target}', vsql.sqlstate_to_int('42710'))
		}
	}
	if change.action == .merge && change.source == change.target {
		return error_with_code('expected distinct branches', vsql.sqlstate_to_int('22023'))
	}
	if change.action == .drop && change.target == backend.branch {
		return error_with_code('switch branches before dropping the current branch', vsql.sqlstate_to_int('55000'))
	}
	backend.branch_change = match change.action {
		.create, .rename {
			head := branch_lookup(mut backend.db, change.source)!
			vsql.BranchChange{ ...change, source_commit: head.commit_cid }
		}
		.drop {
			head := branch_lookup(mut backend.db, change.target)!
			vsql.BranchChange{ ...change, target_commit: head.commit_cid }
		}
		else { change }
	}
}

fn (mut backend PollyBackend) publish_branch_change(change vsql.BranchChange) ! {
	if backend.tx.has_changes() {
		return branch_transaction_error()
	}
	mut guard := backend.acquire_storage()!
	defer {
		guard.release()
	}
	backend.check_branch_write_permission()!
	mut current := storage.open_database(backend.root_dir, backend.default_branch)!
	defer {
		current.close_without_checkpoint()
	}
	backend.apply_branch_change(mut current, change) or {
		return branch_publication_error(err)
	}
}

fn (mut backend PollyBackend) apply_branch_change(mut db storage.PersistentDatabase, change vsql.BranchChange) ! {
	source := storage.Branch{ name: change.source, commit_cid: change.source_commit }
	target := storage.Branch{ name: change.target, commit_cid: change.target_commit }
	match change.action {
		.merge {
			strategy := match change.strategy {
				.reject, .per_key { storage.BranchMergeStrategy.reject }
				.source { storage.BranchMergeStrategy.source }
				.target { storage.BranchMergeStrategy.target }
			}
			mut choices := map[string]storage.BranchMergeStrategy{}
			if change.strategy == .per_key {
				for entry in change.argument.split(',') {
					key, side := entry.split_once(':') or { return error_with_code('invalid conflict choice', 22023) }
					if key == '' || key in choices { return error_with_code('invalid or duplicate conflict key', 22023) }
					choices[key] = match side {
						'SOURCE' { storage.BranchMergeStrategy.source }
						'TARGET' { storage.BranchMergeStrategy.target }
						else { return error_with_code('invalid conflict side', 22023) }
					}
				}
			}
			db.merge_branch_heads_with_choices(target, source, strategy, choices, storage.ChunkConfig.default(), storage.CommitMeta{
				author:    if backend.actor == '' { 'sql' } else { backend.actor }
				message:   backend.commit_message or { 'merge ${change.source} into ${change.target}' }
				timestamp: time.now().unix()
			})!
		}
		.create { db.create_branch_from_head(change.target, source)! }
		.create_at_commit { db.create_branch_at_commit(change.target, change.source_commit)! }
		.drop { db.drop_branch(target)! }
		.rename { db.rename_branch(source, change.target)! }
		.reset { db.reset_branch_head(target, change.source_commit)! }
		.switch_branch { return error('branch switch must execute outside a write transaction') }
		else { backend.apply_repository_statement(mut db, change)! }
	}
}

fn branch_publication_error(err IError) IError {
	return match err.code() {
		22023 { error_with_code(err.msg(), vsql.sqlstate_to_int('22023')) }
		42501 { error_with_code(err.msg(), vsql.sqlstate_to_int('42501')) }
		40001 { error_with_code(err.msg(), vsql.sqlstate_to_int('40001')) }
		42704 { error_with_code(err.msg(), vsql.sqlstate_to_int('42704')) }
		55000 { error_with_code(err.msg(), vsql.sqlstate_to_int('55000')) }
		42710 { error_with_code(err.msg(), vsql.sqlstate_to_int('42710')) }
		23000 { error_with_code(err.msg(), vsql.sqlstate_to_int('23000')) }
		else { err }
	}
}

fn (backend PollyBackend) describe_branch_function(name string) !vsql.TableFunctionPlan {
	if backend.local != none {
		return error_with_code('${name} requires the pollytree engine', vsql.sqlstate_to_int('0A000'))
	}
	columns := if name == 'POLLY_BRANCHES' {
		[
			fts_column('BRANCH_NAME', .is_varchar),
			vsql.Column{ name: vsql.Identifier{ sub_entity_name: 'HEAD_COMMIT' }, typ: vsql.Type{ typ: .is_varchar } },
			fts_column('IS_CURRENT', .is_boolean),
		]
	} else if name == 'POLLY_MERGE_CONFLICTS' {
		[
			fts_column('ROW_KEY_HEX', .is_varchar),
			fts_column('TABLE_NAME', .is_varchar),
			fts_column('INDEX_NAME', .is_varchar),
			fts_column('BASE_ROW', .is_varchar),
			fts_column('TARGET_ROW', .is_varchar),
			fts_column('SOURCE_ROW', .is_varchar),
			fts_column('TARGET_COMMIT', .is_varchar),
			fts_column('SOURCE_COMMIT', .is_varchar),
		]
	} else {
		[
			fts_column('TARGET_COMMIT', .is_varchar),
			fts_column('SOURCE_COMMIT', .is_varchar),
			fts_column('BASE_COMMIT', .is_varchar),
			fts_column('CONFLICT_COUNT', .is_bigint),
			fts_column('CHANGED_KEYS', .is_bigint),
		]
	}
	return vsql.TableFunctionPlan{ columns: columns, detail: name }
}

fn (mut backend PollyBackend) open_branch_function(request vsql.TableFunctionRequest) !vsql.ScanCursor {
	if request.name == 'POLLY_BRANCHES' {
		mut rows := []vsql.BackendRow{}
		for name in backend.db.branch_names() {
			branch := backend.db.branch(name)!
			head := if branch.commit_cid == '' {
				vsql.new_null_value(.is_varchar)
			} else {
				vsql.new_varchar_value(branch.commit_cid)
			}
			rows << vsql.BackendRow{
				key:    name.bytes()
				values: {
					'BRANCH_NAME': vsql.new_varchar_value(name)
					'HEAD_COMMIT': head
					'IS_CURRENT':  vsql.new_boolean_value(name == backend.branch)
				}
			}
		}
		return &SearchResultCursor{ rows: rows }
	}

	if request.args.len != 2 || request.args.any(it.is_null || !it.typ.uses_string()) {
		return error_with_code('${request.name} requires two non-NULL branch names',
			vsql.sqlstate_to_int('22023'))
	}
	target := request.args[0].string_value()
	source := request.args[1].string_value()
	if target == source {
		return error_with_code('merge preview requires distinct branches', vsql.sqlstate_to_int('22023'))
	}
	for name in [target, source] {
		head := backend.db.branch(name) or {
			return error_with_code(err.msg(), vsql.sqlstate_to_int('42704'))
		}
		if head.commit_cid == '' {
			return error_with_code('branch has no commits: ${name}', vsql.sqlstate_to_int('55000'))
		}
	}
	if request.name == 'POLLY_MERGE_CONFLICTS' {
		report := backend.db.merge_report(target, source, storage.ChunkConfig.default(), 0)!
		mut rows := []vsql.BackendRow{cap: report.conflict_keys.len}
		for conflict in report.conflict_keys {
			rows << vsql.BackendRow{
				key:    conflict.key.bytes()
				values: {
					'ROW_KEY_HEX':   vsql.new_varchar_value(conflict.key.bytes().hex())
					'TABLE_NAME':    vsql.new_varchar_value(conflict.table_name)
					'INDEX_NAME':    vsql.new_varchar_value(conflict.index_name)
					'BASE_ROW':      vsql.new_varchar_value(conflict.base_row)
					'TARGET_ROW':    vsql.new_varchar_value(conflict.ours_row)
					'SOURCE_ROW':    vsql.new_varchar_value(conflict.theirs_row)
					'TARGET_COMMIT': vsql.new_varchar_value(report.preview.ours_commit_cid)
					'SOURCE_COMMIT': vsql.new_varchar_value(report.preview.theirs_commit_cid)
				}
			}
		}
		return &SearchResultCursor{ rows: rows }
	}
	preview := backend.db.preview_merge(target, source, storage.ChunkConfig.default())!
	return &SearchResultCursor{
		rows: [vsql.BackendRow{
			values: {
				'TARGET_COMMIT':  vsql.new_varchar_value(preview.ours_commit_cid)
				'SOURCE_COMMIT':  vsql.new_varchar_value(preview.theirs_commit_cid)
				'BASE_COMMIT':    vsql.new_varchar_value(preview.base_commit_cid)
				'CONFLICT_COUNT': vsql.new_bigint_value(i64(preview.conflicts))
				'CHANGED_KEYS':   vsql.new_bigint_value(i64(preview.changed_keys))
			}
		}]
	}
}
