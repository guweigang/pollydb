module storage

import crypto.sha256
import json2

const sql_index_ready_prefix = 'sql_index_ready:'

fn sql_index_readiness_name(spec TypedTableSpec, index SchemaIndexDef) string {
	identity := json2.encode([spec.table.storage_name(), json2.encode(index)])
	return sql_index_ready_prefix + sha256.hexhash(identity)
}

fn qualifies_sql_equality_index(spec TypedTableSpec, index SchemaIndexDef) bool {
	if index.is_json_path() || index.is_fts() || index.is_embedding() {
		return false
	}
	column := spec.table.column(index.column) or { return false }
	if index.is_field_selector() {
		return index.field_selector_plugin() == 'markdown'
	}
	return column.typ == .i64_
}

fn has_sql_index_proof(commit Commit, name string) bool {
	return commit.virtual_roots.any(it.name == name && it.fresh
		&& it.source_data_root_cid == commit.root_cid)
}

// A proof belongs to the exact row and index roots published in a commit.
fn sql_index_proofs(base Commit, root_cid string, specs []TypedTableSpec, rebuilt_tables []string, rebuilt_all bool, rebuilt_indexes []string) []VirtualRootRef {
	mut refs := []VirtualRootRef{}
	for spec in specs {
		for index in spec.indexes {
			if !qualifies_sql_equality_index(spec, index) {
				continue
			}
			name := sql_index_readiness_name(spec, index)
			if rebuilt_all || spec.name() in rebuilt_tables || name in rebuilt_indexes || base.root_cid == ''
				|| has_sql_index_proof(base, name) {
				refs << VirtualRootRef{
					name:                 name
					source_data_root_cid: root_cid
					fresh:                true
				}
			}
		}
	}
	return refs
}

pub fn (session DatabaseSession) equality_index_ready(mut database PersistentDatabase, spec TypedTableSpec, index SchemaIndexDef) !bool {
	commit := database.engine.checkout(session.branch_name)!
	return has_sql_index_proof(commit, sql_index_readiness_name(spec, index))
}

pub fn (session TransactionSession) equality_index_ready(mut database PersistentDatabase, spec TypedTableSpec, index SchemaIndexDef) !bool {
	if session.index_proofs_invalidated {
		return false
	}
	name := sql_index_readiness_name(spec, index)
	if name in session.rebuilt_sql_indexes {
		return true
	}
	if session.working_set.base_commit_cid == '' {
		return false
	}
	commit := database.engine.commit_by_cid(session.working_set.base_commit_cid)!
	return has_sql_index_proof(commit, name)
}

fn (mut database PersistentDatabase) sql_index_base_commit(cid string) !Commit {
	if cid == '' {
		return Commit{}
	}
	return database.engine.commit_by_cid(cid)
}

pub fn (mut database PersistentDatabase) sql_equality_index_at_commit(spec TypedTableSpec, index SchemaIndexDef, cid string) !bool {
	if cid == '' {
		return false
	}
	commit := database.engine.commit_by_cid(cid)!
	return has_sql_index_proof(commit, sql_index_readiness_name(spec, index))
}
