module pollysql

import storage
import vsql

struct UpsertOwner {
	key       []u8
	touched   bool
	ambiguous bool
}

fn (mut backend PollyBackend) conflict_constraint_columns(table vsql.Table, name string) ![]string {
	primary := table.primary_constraint_name()
	if table.primary_key.len > 0 && (name == primary || (primary == primary.to_lower() && name == primary.to_upper())) {
		return table.primary_key
	}
	spec := backend.spec(table)!
	for constraint in backend.tx.sql_constraints(spec.name()) {
		if name != constraint.name && !(constraint.name == constraint.name.to_upper()
			&& name == constraint.name.to_lower()) {
			continue
		}
		if !constraint.is_unique() {
			return error_with_code('ON CONFLICT requires a primary or unique constraint: ${name}',
				vsql.sqlstate_to_int('42809'))
		}
		mut columns := []string{cap: constraint.columns.len}
		for native_name in constraint.columns {
			column := spec.table.column(native_name)!
			index := spec.table.columns.index(column)
			columns << table.columns[index].name.sub_entity_name
		}
		return columns
	}
	return error_with_code('constraint ${name} does not exist on ${table.name}', vsql.sqlstate_to_int('42704'))
}

fn (mut backend PollyBackend) resolve_insert_conflicts(table vsql.Table, changes []vsql.RowChange, target []string, update ?vsql.ConflictUpdate) ![]vsql.RowChange {
	spec := backend.spec(table)!
	keys := backend.upsert_constraint_columns(spec, target)!
	if changes.len == 0 {
		return changes
	}
	mut owners := map[string]UpsertOwner{}
	mut direct := false
	mut view := storage.TableView{}
	mut probed := map[string]bool{}
	// The conflict token and physical key must agree on equality.
	// CHAR padding, temporal and numeric normalization need the token map.
	if keys.len == 1 && keys[0].len > 0 && keys[0].map(it.name) == spec.table.primary_key
		&& keys[0].all(it.typ in [.i64_, .bool_, .string_, .bytes_] && !it.fixed_characters
			&& it.sql_temporal_kind == .none && it.sql_fixed_kind == .none) {
		view, direct = backend.primary_lookup(spec)!
	}
	if !direct {
		mut columns := []string{}
		for key in keys {
			for col in key {
				if col.name !in columns { columns << col.name }
			}
		}
		mut cursor := backend.tx.table_cursor(spec.name(), []u8{}, 0)!
		cursor.project(columns)!
		for {
			stored, found := cursor.next_row()!
			if !found { break }
			for token in upsert_tokens(stored.data, keys)! {
				owners[token] = UpsertOwner{ key: stored.primary_key, ambiguous: token in owners }
			}
		}
	}

	mut resolved := []vsql.RowChange{cap: changes.len}
	timestamp := storage.current_datetime_string()
	codec := storage.TypedRowCodec.new(spec.table)
	for change in changes {
		proposed, _ := backend.convert_write_row(table, spec, change.row.values, none, timestamp)!
		_ = codec.encode(proposed)!
		tokens := upsert_tokens(proposed, keys)!
		if direct && tokens.len > 0 {
			probe_primary_owner(view, spec.table, proposed, tokens[0], mut owners, mut probed)!
		}
		mut conflict := ''
		for token in tokens {
			if token in owners {
				conflict = token
				break
			}
		}
		if conflict == '' {
			for token in tokens {
				owners[token] = UpsertOwner{ touched: true }
			}
			row := backend.backend_row(table, spec, storage.TypedSchemaRow{ data: proposed })!
			resolved << vsql.RowChange{.insert, row}
			continue
		}

		rewrite := update or { continue }
		owner := owners[conflict]!
		if owner.ambiguous {
			return error_with_code('23505: more than one native row owns the conflict key',
				vsql.sqlstate_to_int('23505'))
		}
		if owner.touched {
			return error_with_code('ON CONFLICT DO UPDATE cannot affect the same row twice',
				vsql.sqlstate_to_int('21000'))
		}
		stored := backend.tx.get_row(spec.name(), owner.key)!
		current := backend.backend_row(table, spec, stored)!
		excluded := backend.backend_row(table, spec, storage.TypedSchemaRow{ data: proposed })!
		updated, matched := rewrite(current, excluded)!
		if !matched {
			continue
		}
		updated_data, _ := backend.convert_write_row(table, spec, updated.values, stored.data, '')!
		new_tokens := upsert_tokens(updated_data, keys)!
		if direct && new_tokens.len > 0 {
			probe_primary_owner(view, spec.table, updated_data, new_tokens[0], mut owners, mut probed)!
		}
		owners.delete(conflict)
		for token in new_tokens {
			if token in owners {
				return error_with_code('23505: duplicate conflict key on ${spec.name()}',
					vsql.sqlstate_to_int('23505'))
			}
			owners[token] = UpsertOwner{ touched: true }
		}
		resolved << vsql.RowChange{.update, updated}
	}
	return resolved
}

fn (backend PollyBackend) upsert_constraint_columns(spec storage.TypedTableSpec, target []string) ![][]storage.ColumnDef {
	mut candidates := [spec.table.primary_key]
	for constraint in backend.tx.sql_constraints(spec.name()) {
		if constraint.is_unique() && !candidates.any(it.sorted() == constraint.columns.sorted()) {
			candidates << constraint.columns
		}
	}
	if target.len > 0 {
		key := native_constraint_columns(spec, target)!.sorted()
		candidates = candidates.filter(it.sorted() == key)
		if candidates.len == 0 {
			return error_with_code('conflict target must identify a primary or unique key on ${spec.name()}',
				vsql.sqlstate_to_int('42P10'))
		}
	}
	mut columns := [][]storage.ColumnDef{cap: candidates.len}
	for candidate in candidates {
		mut key := []storage.ColumnDef{cap: candidate.len}
		for name in candidate {
			key << spec.table.column(name)!
		}
		columns << key
	}
	return columns
}

fn upsert_tokens(row storage.TypedRowData, keys [][]storage.ColumnDef) ![]string {
	mut tokens := []string{cap: keys.len}
	for i, columns in keys {
		key, applies := storage.sql_constraint_key(row, columns)!
		if applies {
			tokens << '${i}:${key}'
		}
	}
	return tokens
}

// Probe each token at most once. Moving a key can vacate it within this
// statement, so a later row must not rediscover the original owner.
fn probe_primary_owner(view storage.TableView, table storage.TableDef, row storage.TypedRowData, token string, mut owners map[string]UpsertOwner, mut probed map[string]bool) ! {
	if token in probed { return }
	probed[token] = true
	key := primary_key(table, row)!
	if view.contains_key(key)! {
		owners[token] = UpsertOwner{ key: key }
	}
}
