module storage

import time

struct SQLParentChange {
	deleted bool
	values  []ColumnValue
}

struct SQLReferentialEdit {
mut:
	primary_key []u8
	row         TypedRowData
	changed     map[string]bool
	delete      bool
}

// Apply the originating statement and all of its referential actions against
// private trees. The caller publishes only after final constraint validation.
fn apply_sql_referential_actions(initial TypedTransaction, direct TypedTransactionResult, writes TypedWriteSet, constraints map[string][]SQLConstraint, cfg ChunkConfig) !TypedTransactionResult {
	if !constraints.values().any(it.any(it.referenced_table != ''
		&& (it.on_delete != .no_action || it.on_update != .no_action))) {
		return direct
	}
	utc := time.utc()
	clock := utc.local()
	offset := i16((clock.local_unix() - utc.unix()) / 60)
	mut before := initial
	mut after := direct.tx
	mut pending := writes
	mut changed := map[string]bool{}
	mut visited := map[string]bool{}
	for {
		next := sql_referential_edits(before, after, pending, constraints, clock, offset)!
		if next.len() == 0 {
			break
		}
		if after.tree.root.cid in visited {
			return sql_constraint_error('23503', 'cyclic foreign key actions did not converge')
		}
		visited[after.tree.root.cid] = true
		for op in next.ops {
			changed[op.table_name] = true
		}
		before = after
		normalized := normalize_temporal_write_set(after, next)!
		after = after.apply_write_set(normalized, cfg)!.tx
		pending = next
	}
	if changed.len == 0 {
		return direct
	}
	for name in changed.keys() {
		spec := after.table_spec(name)!
		view := TableView.new(after.tree, spec.table.storage_name())
		_ = constraint_keys(view, spec.table, spec.table.primary_key_columns()!, 'PRIMARY KEY')!
	}
	return TypedTransactionResult{
		...direct
		tx:   after
		diff: initial.tree.diff_for_write(after.tree, cfg)
	}
}

fn sql_referential_edits(before TypedTransaction, after TypedTransaction, writes TypedWriteSet, constraints map[string][]SQLConstraint, clock time.Time, offset i16) !TypedWriteSet {
	mut result := TypedWriteSet.new()
	mut changed_parents := map[string]bool{}
	for op in writes.ops {
		changed_parents[op.table_name] = true
	}
	for name in constraints.keys().sorted() {
		spec := after.table_spec(name)!
		mut edits := map[string]SQLReferentialEdit{}
		for fk in constraints[name] {
			if fk.referenced_table !in changed_parents
				|| (fk.on_delete == .no_action && fk.on_update == .no_action) {
				continue
			}
			parent_changes := sql_referential_parent_changes(before, after, writes, fk)!
			if parent_changes.len == 0 || after.tree.root.cid == '' {
				continue
			}
			columns := constraint_columns(spec.table, fk.columns)!
			view := TableView.new(after.tree, spec.table.storage_name())
			codec := TypedRowCodec.new(spec.table)
			mut cursor := view.raw_cursor([]u8{}, 0)!
			for {
				item := cursor.next() or {
					if err.msg() == 'iterator exhausted' {
						break
					}
					return err
				}
				row := codec.decode(item.value)!
				key, applies := sql_constraint_key(row, columns)!
				if !applies {
					continue
				}
				change := parent_changes[key] or { continue }
				action := if change.deleted { fk.on_delete } else { fk.on_update }
				if action == .restrict {
					return sql_constraint_error('23503', 'foreign key ${fk.name} on ${name} restricts this change')
				}
				if action == .no_action {
					continue
				}
				id := item.primary_key.hex()
				mut edit := edits[id] or {
					SQLReferentialEdit{ primary_key: item.primary_key, row: row.clone() }
				}
				if action == .cascade && change.deleted {
					edit.delete = true
				} else if !edit.delete {
					for i, column in columns {
						value := match action {
							.cascade { change.values[i] }
							.set_null { ColumnValue(NullValue{}) }
							.set_default {
								default_value, _ := column.sql_default_value(clock, offset)!
								default_value
							}
							else { return error('unhandled referential action') }
						}
						previous := edit.row.get(column.name)!
						if column.name in edit.changed && !column_values_equal(previous, value) {
							return sql_constraint_error('23503', 'foreign key actions assign conflicting values to ${name}.${column.name}')
						}
						if !column_values_equal(previous, value) {
							edit.row.set(column.name, value)
							edit.changed[column.name] = true
						}
					}
				}
				edits[id] = edit
			}
		}
		for id in edits.keys().sorted() {
			edit := edits[id]
			if edit.delete {
				result.delete(name, edit.primary_key)
			} else if edit.changed.len > 0 {
				for field in edit.changed.keys() {
					column := spec.table.column(field)!
					if !column.nullable && edit.row.get(field)! is NullValue {
						return sql_constraint_error('23502', 'null value in column ${field}')
					}
				}
				result.put_with_changed_columns(name, edit.primary_key, edit.row, edit.changed.keys())
			}
		}
	}
	return result
}

fn sql_referential_parent_changes(before TypedTransaction, after TypedTransaction, writes TypedWriteSet, fk SQLConstraint) !map[string]SQLParentChange {
	old := before.indexed_view(fk.referenced_table)!
	new := after.indexed_view(fk.referenced_table)!
	columns := constraint_columns(old.schema.codec.table, fk.referenced_columns)!
	mut moved := map[string][]u8{}
	for move in writes.sql_key_moves {
		if move.table_name == fk.referenced_table {
			moved[move.old_key.hex()] = move.new_key
		}
	}
	mut changes := map[string]SQLParentChange{}
	mut seen := map[string]bool{}
	for op in writes.ops {
		if op.table_name != fk.referenced_table {
			continue
		}
		if op.primary_key.hex() in seen {
			continue
		}
		seen[op.primary_key.hex()] = true
		if old.schema.table.tree.root.cid == '' || !old.schema.table.has(op.primary_key) {
			continue
		}
		row := old.get(op.primary_key)!.data
		key, applies := sql_constraint_key(row, columns)!
		if !applies {
			continue
		}
		new_key := moved[op.primary_key.hex()] or { op.primary_key }
		if new.schema.table.tree.root.cid == '' || !new.schema.table.has(new_key) {
			changes[key] = SQLParentChange{ deleted: true }
			continue
		}
		next := new.get(new_key)!.data
		next_key, next_applies := sql_constraint_key(next, columns)!
		if next_applies && next_key == key {
			continue
		}
		mut values := []ColumnValue{cap: columns.len}
		for column in columns {
			values << next.get(column.name)!
		}
		changes[key] = SQLParentChange{ values: values }
	}
	return changes
}
