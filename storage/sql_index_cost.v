module storage

import core

// SQL has already checked index readiness. Count the same half-open bounds
// as the cursor, including composite suffixes and empty intersections.
fn count_sql_batch(root string, table TableDef, index SchemaIndexDef, req IndexBatchRequest, mut store NodeByteStore, mut cache core.FifoCache[int]) !int {
	prefix := database_index_entry_prefix(table.storage_name(), index.name)
	bounds := new_index_batch(prefix, index, index.value_column(table)!, req)!
	if bounds.done || root == '' { return 0 }
	return index_range_count(root, bounds.start, bounds.end, mut store, mut cache)
}

pub fn (mut db PersistentDatabase) sql_index_batch_count(cid string, table TableDef, index SchemaIndexDef, req IndexBatchRequest) !int {
	commit := db.engine.commit_by_cid(cid)!
	root := typed_index_reader_index_root_cid(commit, table.storage_name(), index.name, commit.root_cid)
	rows := typed_index_reader_row_root_cid(commit, table.storage_name(), commit.root_cid)
	source_root, mut source := db.snapshot_index_source(table, index, rows, root)!
	return count_sql_batch(source_root, table, index, req, mut source, mut db.index_counts)
}

pub fn (session TransactionSession) sql_index_batch_count(spec TypedTableSpec, index SchemaIndexDef, req IndexBatchRequest) !int {
	view := session.working_set.transaction().indexed_view(spec.name())!
	tree := view.index_view_by_name(index.name)!.tree
	mut store := TransactionRangeStore{ nodes: tree.nodes }
	mut cache := core.FifoCache[int]{}
	return count_sql_batch(tree.root.cid, spec.table, index, req, mut store, mut cache)
}
