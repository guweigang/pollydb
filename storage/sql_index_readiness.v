module storage

import crypto.sha256
import json2

const sql_index_ready_prefix = 'sql_index_ready:'

fn sql_index_readiness_name(spec TypedTableSpec, index SchemaIndexDef) string {
	// The catalog reconstructs plain and composite indexes with the
	// constructor default for the unused JSON type. Native struct literals
	// can have a different default before the first reopen.
	canonical := if !index.is_json_path() && !index.is_field_selector() && !index.is_fts() && !index.is_embedding() {
		SchemaIndexDef{ ...index, json_field_type: .string_ }
	} else {
		index
	}
	identity := json2.encode([spec.table.storage_name(), json2.encode(canonical)])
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
	if column.typ == .i64_ {
		return true
	}
	return index.is_composite() && column.typ == .string_
		&& !column.fixed_characters && column.sql_temporal_kind == .none
		&& column.sql_fixed_kind == .none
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

// A native write may omit a nullable field. It decodes as NULL but can
// have no index entry. For a proven single-valued index, equal cardinality
// is required before using its order without a predicate on that field.
pub fn (mut database PersistentDatabase) sql_index_covers_all_rows(spec TypedTableSpec, index SchemaIndexDef, cid string) !bool {
	commit := database.engine.commit_by_cid(cid)!
	table := spec.table.storage_name()
	rows := database_table_row_prefix(table)
	entries := database_index_entry_prefix(table, index.name)
	row_root := typed_index_reader_row_root_cid(commit, table, commit.root_cid)
	index_root := typed_index_reader_index_root_cid(commit, table, index.name, commit.root_cid)
	row_count := index_range_count(row_root, rows, prefix_upper_bound(rows)!, mut database.engine.repository.node_store, mut database.index_counts)!
	source_root, mut source := database.snapshot_index_source(spec.table, index, row_root, index_root)!
	entry_count := index_range_count(source_root, entries, prefix_upper_bound(entries)!, mut source, mut database.index_counts)!
	return row_count == entry_count
}

pub fn (session TransactionSession) sql_index_covers_all_rows(spec TypedTableSpec, index SchemaIndexDef) !bool {
	view := session.working_set.transaction().indexed_view(spec.name())!
	idx := view.index_view_by_name(index.name)!
	table := view.schema.table
	rows := table.row_prefix()
	entries := idx.entry_prefix()
	mut row_store := TransactionRangeStore{ nodes: table.tree.nodes }
	mut index_store := TransactionRangeStore{ nodes: idx.tree.nodes }
	row_count := Tree.count_range_in_byte_store(table.tree.root.cid, rows, prefix_upper_bound(rows)!, mut row_store)!
	entry_count := Tree.count_range_in_byte_store(idx.tree.root.cid, entries, prefix_upper_bound(entries)!, mut index_store)!
	return row_count == entry_count
}
