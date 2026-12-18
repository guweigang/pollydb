module storage

// Direct typed writes already maintain ordinary indexes. Only external
// selectors need the database directory to expand their values.
fn normalize_selector_writes(root_dir string, commit Commit, base Tree, next Tree, specs []TypedTableSpec, writes TypedWriteSet, cfg ChunkConfig) !Tree {
	mut selectors := []TypedTableSpec{}
	mut names := map[string]bool{}
	for spec in specs {
		indexes := spec.indexes.filter(it.is_field_selector() && !it.is_fts() && !it.is_embedding())
		if indexes.len > 0 {
			selectors << TypedTableSpec{ table: spec.table, indexes: indexes }
			names[spec.table.name] = true
		}
	}
	if selectors.len == 0 || base.root.cid == next.root.cid { return next }
	mut changed := map[string]map[string][]u8{}
	for op in writes.operations() {
		if op.table_name in names {
			changed[op.table_name][op.primary_key.hex()] = op.primary_key.clone()
		}
	}
	return normalize_changed_indexes(root_dir, base, next, selectors, changed, cfg,
		can_patch_index_base(commit, base, selectors, changed))
}

// A raw import can leave entries from an older row image. For indexes with
// readiness proofs, only derive old keys from a proven snapshot.
fn can_patch_index_base(commit Commit, base Tree, specs []TypedTableSpec, changed map[string]map[string][]u8) bool {
	if commit.root_cid != base.root.cid { return false }
	if base.root.cid == '' { return true }
	for spec in specs {
		if spec.table.name !in changed { continue }
		for index in spec.indexes {
			if qualifies_sql_equality_index(spec, index) && !has_sql_index_proof(commit, sql_index_readiness_name(spec, index)) {
				return false
			}
		}
	}
	return true
}

fn index_cleanup_lookup(tree Tree, key []u8) !(KVPair, bool) {
	if tree.root.cid == '' { return KVPair{}, false }
	item := tree.get(key) or {
		if err.msg().starts_with('key not found:') || err.msg().starts_with('lower bound not found:') {
			return KVPair{}, false
		}
		return err
	}
	return item, true
}

// A field selector can emit overlapping sets of keys on successive writes.
// Queue deletes first and let the final row replace them, including payloads
// whose index key did not change.
fn queue_row_indexes(root_dir string, spec TypedTableSpec, pk []u8, raw []u8, remove bool, mut edits map[string]Mutation) ! {
	codec := TypedRowCodec.new(spec.table)
	row := codec.decode(raw)!
	for index in spec.indexes {
		if index.is_fts() || index.is_embedding() || !row.has(index.column) { continue }
		values := persistent_typed_index_values_from_row(root_dir, row, index, spec.table)!
		if values.len == 0 { continue }
		column := index.value_column(spec.table)!
		view := IndexView.new(Tree{}, spec.table.storage_name(), index.name)
		payload := if remove { []u8{} } else { typed_index_stored_value(index, codec, row, raw)! }
		for value in values {
			key := view.key_for(TypedValueEncoder.encode_index_value(value, column)!, pk)
			edits[key.bytestr()] = if remove {
				Mutation.delete(key)
			} else {
				Mutation.put(key, payload)
			}
		}
	}
}

fn normalize_changed_indexes(root_dir string, base Tree, next Tree, specs []TypedTableSpec, changed map[string]map[string][]u8, cfg ChunkConfig, trusted bool) !Tree {
	if changed.len == 0 { return next }
	mut count := 0
	for _, rows in changed { count += rows.len }
	if !trusted || count > 1024 {
		rebuilt, _ := rebuild_persistent_typed_indexes_for_changed_rows(root_dir, next, specs, changed, cfg)!
		return rebuilt
	}
	mut edits := map[string]Mutation{}
	for spec in specs {
		if spec.table.name !in changed { continue }
		view := TableView.new(Tree{}, spec.table.storage_name())
		for _, pk in changed[spec.table.name] {
			key := view.key_for(pk)
			old, had := index_cleanup_lookup(base, key)!
			current, has := index_cleanup_lookup(next, key)!
			if had == has && old.value == current.value { continue }
			if had {
				queue_row_indexes(root_dir, spec, pk, old.value, true, mut edits) or {
					// Old external content may have been retired. A scan still
					// finds stale keys without opening the old document.
					rebuilt, _ := rebuild_persistent_typed_indexes_for_changed_rows(root_dir, next, specs, changed, cfg)!
					return rebuilt
				}
			}
			if has { queue_row_indexes(root_dir, spec, pk, current.value, false, mut edits)! }
		}
	}
	mut mutations := []Mutation{}
	for _, edit in edits {
		item, exists := index_cleanup_lookup(next, edit.key)!
		if (edit.op == .delete && exists) || (edit.op == .put && (!exists || item.value != edit.value)) {
			mutations << edit
		}
	}
	if mutations.len == 0 { return next }
	if mutations.all(it.op == .delete) {
		root := next.root_node()!
		if NodeLayout.from_bytes(root.data)!.subtree_count()! == mutations.len { return Tree{} }
	}
	return next.apply_mutations_no_duplicates(mutations, cfg)!.tree
}
