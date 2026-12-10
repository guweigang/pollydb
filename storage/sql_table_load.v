module storage

// The SQL adapter calls this for a transaction consisting of BEGIN,
// TRUNCATE, COPY into the same table, and COMMIT.
pub fn (mut session TransactionSession) mark_sql_table_load(table string) {
	session.sql_table_load = table
}

// A restore of a new table can publish on a newer branch head if both
// snapshots still have that table empty, its schema is unchanged, and the
// load has no foreign-key dependencies. Replay the typed rows so storage
// maintains indexes and aggregates against the newer snapshot.
fn (session TransactionSession) replay_sql_table_load(mut current TransactionSession) ! {
	name := session.sql_table_load
	conflict := sql_constraint_error('40001', 'table or its dependencies changed during COPY')
	if session.has_catalog_changes() {
		return conflict
	}
	old := session.table_spec(name) or { return conflict }
	live := current.table_spec(name) or { return conflict }
	if old != live || session.sql_constraints(name) != current.sql_constraints(name) {
		return conflict
	}
	if sql_load_has_foreign_keys(session.sql_table_constraints, name)
		|| sql_load_has_foreign_keys(current.sql_table_constraints, name)
		|| sql_load_table_has_rows(session.working_set.base_tree, old.table)!
		|| sql_load_table_has_rows(current.working_set.base_tree, live.table)! {
		return conflict
	}
	mut writes := TypedWriteSet.new()
	mut rows := session.table_cursor(name, []u8{}, 0)!
	for {
		row, found := rows.next_row()!
		if !found {
			break
		}
		writes.put(name, row.primary_key, row.data)
	}
	current.apply_write_set(writes, ChunkConfig.default())!
}

fn sql_load_has_foreign_keys(constraints map[string][]SQLConstraint, name string) bool {
	for owner, definitions in constraints {
		for constraint in definitions {
			if constraint.referenced_table != ''
				&& (owner == name || constraint.referenced_table == name) {
				return true
			}
		}
	}
	return false
}

fn sql_load_table_has_rows(tree Tree, table TableDef) !bool {
	if tree.root.cid == '' {
		return false
	}
	mut cursor := TableView.new(tree, table.storage_name()).raw_cursor([]u8{}, 1)!
	_ := cursor.next() or {
		if err.msg() == 'iterator exhausted' {
			return false
		}
		return err
	}
	return true
}
