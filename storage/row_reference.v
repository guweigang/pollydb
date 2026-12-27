module storage

pub struct RowReference {
pub:
	table      string
	key        []u8
	commit_cid string
}

// An exact bounded seek distinguishes a missing address from a failed read.
pub fn (mut db PersistentDatabase) resolve_row_ref(ref RowReference) !(TypedSchemaRow, bool) {
	mut reader := db.snapshot_table_reader_for_commit(ref.commit_cid, ref.table)!
	if reader.root_cid != '' {
		rows := reader.scan_rows_from(ref.key, 1)!
		if rows.len == 1 && rows[0].primary_key == ref.key {
			return rows[0], true
		}
	}
	return TypedSchemaRow{}, false
}

pub struct RowChange {
pub:
	commit_cid   string
	parent_cid   string
	operation    string
	committed_at i64
}

pub fn (mut db PersistentDatabase) row_history(ref RowReference, budget int) ![]RowChange {
	if budget < 1 || budget > 1000 {
		return error('commit budget must be between 1 and 1000')
	}
	mut changes := []RowChange{}
	mut cid := ref.commit_cid
	mut current, mut exists := db.resolve_row_ref(ref)!
	for _ in 0 .. budget {
		commit := db.repository_commit(cid)!
		parent := commit.parent_cids[0] or { '' }
		mut before := TypedSchemaRow{}
		mut found := false
		if parent != '' {
			before, found = db.resolve_row_ref(RowReference{ ...ref, commit_cid: parent })!
		}
		if exists != found || (exists && current.data.fields() != before.data.fields()) {
			op := if !exists {
				'DELETE'
			} else if !found {
				'INSERT'
			} else {
				'UPDATE'
			}
			changes << RowChange{cid, parent, op, commit.meta.timestamp}
		}
		if parent == '' { break }
		cid = parent
		current = before
		exists = found
	}
	return changes
}
