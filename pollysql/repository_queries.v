module pollysql

import encoding.base64
import json2
import storage
import vsql

const repository_functions = ['POLLY_REPOSITORY_STATUS', 'POLLY_TAGS', 'POLLY_REMOTES', 'POLLY_COMMIT',
	'POLLY_REPOSITORY_CATALOG', 'POLLY_CROSS_MERGE_PREVIEW']

fn (backend PollyBackend) describe_repository_function(name string) !vsql.TableFunctionPlan {
	if backend.local != none {
		return error_with_code('${name} requires the pollytree engine', vsql.sqlstate_to_int('0A000'))
	}
	columns := match name {
		'POLLY_REPOSITORY_STATUS' {
			[
				fts_column('DEFAULT_BRANCH', .is_varchar),
				fts_column('CURRENT_BRANCH', .is_varchar),
				fts_column('BRANCH_COUNT', .is_bigint),
				fts_column('TABLE_COUNT', .is_bigint),
				fts_column('DATA_DURABLE', .is_boolean),
				fts_column('INDEX_SNAPSHOTS_FRESH', .is_boolean),
				fts_column('CHECKPOINT_PENDING', .is_boolean),
			]
		}
		'POLLY_CROSS_MERGE_PREVIEW' {
			[fts_column('PREVIEW_JSON', .is_varchar)]
		}
		'POLLY_REPOSITORY_CATALOG' {
			[fts_column('CATALOG_BASE64', .is_varchar)]
		}
		'POLLY_TAGS' {
			[fts_column('TAG_NAME', .is_varchar), fts_column('COMMIT_CID', .is_varchar)]
		}
		'POLLY_REMOTES' {
			[
				fts_column('REMOTE_NAME', .is_varchar),
				fts_column('KIND', .is_varchar),
				fts_column('LOCATION', .is_varchar),
				fts_column('REPOSITORY', .is_varchar),
			]
		}
		else {
			[
				fts_column('COMMIT_CID', .is_varchar),
				fts_column('ROOT_CID', .is_varchar),
				fts_column('PARENT_CIDS', .is_varchar),
				fts_column('AUTHOR', .is_varchar),
				fts_column('MESSAGE', .is_varchar),
				fts_column('COMMIT_TIMESTAMP', .is_bigint),
			]
		}
	}
	return vsql.TableFunctionPlan{ columns: columns, detail: name }
}

fn (mut backend PollyBackend) open_repository_function(request vsql.TableFunctionRequest) !vsql.ScanCursor {
	match request.name {
		'POLLY_REPOSITORY_STATUS' {
			report := backend.db.status_report()!
			return &SearchResultCursor{
				rows: [vsql.BackendRow{
					values: {
						'DEFAULT_BRANCH':        vsql.new_varchar_value(report.default_branch)
						'CURRENT_BRANCH':        vsql.new_varchar_value(backend.branch)
						'BRANCH_COUNT':          vsql.new_bigint_value(i64(report.branch_count))
						'TABLE_COUNT':           vsql.new_bigint_value(i64(report.registered_tables))
						'DATA_DURABLE':          vsql.new_boolean_value(report.data_durable)
						'INDEX_SNAPSHOTS_FRESH': vsql.new_boolean_value(report.index_snapshots_fresh)
						'CHECKPOINT_PENDING':    vsql.new_boolean_value(report.checkpoint_journal_exists)
					}
				}]
			}
		}
		'POLLY_CROSS_MERGE_PREVIEW' {
			if request.args.len != 2 || request.args.any(it.is_null || !it.typ.uses_string()) {
				return error_with_code('cross merge preview requires a database and review request', 22023)
			}
			if !backend.managed_authorization || backend.s3_repository != none {
				return error_with_code('cross merge preview requires managed local databases', 42501)
			}
			peer := lookup_repository_database(request.args[0].string_value())!
			if peer.is_s3() || peer.location == backend.root_dir {
				return error_with_code('cross merge preview requires distinct local databases', 22023)
			}
			backend.connection.authorize_peer_access(peer.connection_name, vsql.SqlAccess{
				level: .reader
				head: .observe
				branch: 'main'
				operation: 'cross_merge_preview'
			})!
			mut source := storage.PersistentRepository.open_default(peer.location, peer.default_branch)!
			defer { source.close_without_checkpoint() }
			mut target := storage.PersistentRepository.open_default(backend.root_dir, backend.default_branch)!
			defer { target.close_without_checkpoint() }
			preview := storage.preview_cross_merge(mut source, mut target, request.args[1].string_value())!
			return &SearchResultCursor{rows: [vsql.BackendRow{
				values: {'PREVIEW_JSON': vsql.new_varchar_value(preview)}
			}]}
		}
		'POLLY_REPOSITORY_CATALOG' {
			return &SearchResultCursor{
				rows: [vsql.BackendRow{
					values: {
						'CATALOG_BASE64': vsql.new_varchar_value(base64.encode(backend.db.repository_catalog_snapshot()))
					}
				}]
			}
		}
		'POLLY_TAGS', 'POLLY_REMOTES' {
			return backend.open_repository_references(request.name)
		}
		else {
			if request.args.len != 1 || request.args[0].is_null || !request.args[0].typ.uses_string() {
				return error_with_code('POLLY_COMMIT requires a commit ID', vsql.sqlstate_to_int('22023'))
			}
			commit := backend.db.repository_commit(request.args[0].string_value().to_lower()) or {
				return branch_publication_error(err)
			}
			return &SearchResultCursor{
				rows: [vsql.BackendRow{
					values: {
						'COMMIT_CID':       vsql.new_varchar_value(commit.cid)
						'ROOT_CID':         vsql.new_varchar_value(commit.root_cid)
						'PARENT_CIDS':      vsql.new_varchar_value(json2.encode(commit.parent_cids))
						'AUTHOR':           vsql.new_varchar_value(commit.meta.author)
						'MESSAGE':          vsql.new_varchar_value(commit.meta.message)
						'COMMIT_TIMESTAMP': vsql.new_bigint_value(commit.meta.timestamp)
					}
				}]
			}
		}
	}
}

fn (backend PollyBackend) open_repository_references(function string) !vsql.ScanCursor {
	refs := storage.read_repository_references(backend.root_dir)!
	mut rows := []vsql.BackendRow{}
	if function == 'POLLY_TAGS' {
		mut names := refs.tags.keys()
		names.sort()
		for name in names {
			rows << vsql.BackendRow{
				key:    name.bytes()
				values: {
					'TAG_NAME':   vsql.new_varchar_value(name)
					'COMMIT_CID': vsql.new_varchar_value(refs.tags[name])
				}
			}
		}
	} else {
		mut names := refs.remotes.keys()
		names.sort()
		for name in names {
			remote := refs.remotes[name]
			rows << vsql.BackendRow{
				key:    name.bytes()
				values: {
					'REMOTE_NAME': vsql.new_varchar_value(name)
					'KIND':        vsql.new_varchar_value(if remote.local {
						'database'
					} else {
						'http'
					})
					'LOCATION':    vsql.new_varchar_value(remote.location)
					'REPOSITORY':  vsql.new_varchar_value(remote.repository)
				}
			}
		}
	}
	return &SearchResultCursor{ rows: rows }
}
