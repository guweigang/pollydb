module storage

import json2
import strconv
import time
import vsql

const sql_constraints_extension = 'sql_constraints_v1'

pub enum SQLReferentialAction {
	no_action
	restrict
	cascade
	set_null
	set_default
}

pub struct SQLConstraint {
pub:
	name               string
	columns            []string
	referenced_table   string
	referenced_columns []string
	on_delete          SQLReferentialAction
	on_update          SQLReferentialAction
	check_expression   string
	check_aliases      []string
	check_table        vsql.Identifier
	pg_identifiers     bool
}

pub fn (constraint SQLConstraint) is_unique() bool {
	return constraint.referenced_table == '' && constraint.check_expression == ''
}

fn sql_constraint_error(state string, message string) IError {
	code := strconv.parse_int(state, 36, 32) or { 0 }
	return error_with_code('${state}: ${message}', int(code))
}

pub fn (session DatabaseSession) sql_constraints(table string) []SQLConstraint {
	return session.sql_table_constraints[table] or { []SQLConstraint{} }
}

pub fn (session TransactionSession) sql_constraints(table string) []SQLConstraint {
	return session.sql_table_constraints[table] or { []SQLConstraint{} }
}

pub fn (mut session TransactionSession) stage_sql_constraints(table string, constraints []SQLConstraint) ! {
	if constraints.len == 0 {
		return
	}
	mut next := session.sql_table_constraints.clone()
	mut all := session.sql_constraints(table).clone()
	all << constraints
	next[table] = all
	validate_sql_constraint_catalog(next, session.working_set.tx.specs)!
	validate_sql_constraint_tree(session.working_set.tx.current_tree(), session.working_set.tx.specs,
		next)!
	session.sql_table_constraints = next
	session.sql_constraints_dirty = true
}

fn (session TransactionSession) validate_constraint_table_drop(name string) ! {
	for owner, constraints in session.sql_table_constraints {
		if owner == name {
			continue
		}
		for constraint in constraints {
			if constraint.referenced_table == name {
				return sql_constraint_error('2BP01', 'table ${name} is referenced by ${owner}.${constraint.name}')
			}
		}
	}
}

fn (mut session TransactionSession) remove_sql_constraints_referencing(tables []string) {
	for owner in session.sql_table_constraints.keys() {
		if owner in tables {
			continue
		}
		constraints := session.sql_constraints(owner)
		next := constraints.filter(it.referenced_table !in tables)
		if next.len < constraints.len {
			if next.len == 0 {
				session.sql_table_constraints.delete(owner)
			} else {
				session.sql_table_constraints[owner] = next
			}
			session.sql_constraints_dirty = true
		}
	}
}

fn validate_sql_constraint_catalog(constraints map[string][]SQLConstraint, specs map[string]TypedTableSpec) ! {
	for table, definitions in constraints {
		spec := specs[table] or { return error('unknown SQL constraint table: ${table}') }
		mut names := map[string]bool{}
		for constraint in definitions {
			if constraint.name == '' || constraint.name in names {
				return sql_constraint_error('42710', 'invalid or duplicate constraint on ${table}: ${constraint.name}')
			}
			names[constraint.name] = true
			if constraint.check_expression != '' {
				_ = compile_sql_check(spec.table, constraint)!
				continue
			}
			columns := constraint_columns(spec.table, constraint.columns)!
			if constraint.referenced_table == '' {
				if constraint.referenced_columns.len != 0 {
					return error('UNIQUE constraint ${constraint.name} contains referenced columns')
				}
				continue
			}
			parent := specs[constraint.referenced_table] or {
				return sql_constraint_error('42P01', 'referenced table does not exist: ${constraint.referenced_table}')
			}
			referenced := constraint_columns(parent.table, constraint.referenced_columns)!
			parent_keys := constraints[parent.name()] or { []SQLConstraint{} }
			if !is_sql_candidate_key(parent.table, parent_keys, constraint.referenced_columns) {
				return sql_constraint_error('42830', 'foreign key ${constraint.name} requires a primary or unique key on ${parent.name()}')
			}
			if referenced.len != columns.len {
				return sql_constraint_error('42830', 'foreign key ${constraint.name} has different local and referenced column counts')
			}
			for i, column in columns {
				if !compatible_constraint_columns(column, referenced[i]) {
					return sql_constraint_error('42804', 'foreign key ${constraint.name} has incompatible columns ${column.name} and ${referenced[i].name}')
				}
			}
		}
	}
}

fn is_sql_candidate_key(table TableDef, constraints []SQLConstraint, columns []string) bool {
	sorted := columns.sorted()
	if table.primary_key.sorted() == sorted {
		return true
	}
	return constraints.any(it.is_unique() && it.columns.sorted() == sorted)
}

fn compatible_constraint_columns(left ColumnDef, right ColumnDef) bool {
	floating := left.typ in [.f32_, .f64_] && right.typ in [.f32_, .f64_]
	return (left.typ == right.typ || floating)
		&& left.sql_temporal_kind == right.sql_temporal_kind
		&& (left.sql_fixed_kind == .none) == (right.sql_fixed_kind == .none)
		&& left.fixed_characters == right.fixed_characters
}

fn constraint_columns(table TableDef, names []string) ![]ColumnDef {
	if names.len == 0 {
		return sql_constraint_error('42601', 'constraint must have at least one column on ${table.name}')
	}
	mut seen := map[string]bool{}
	mut columns := []ColumnDef{cap: names.len}
	for name in names {
		if name in seen {
			return sql_constraint_error('42601', 'duplicate column in constraint: ${name}')
		}
		seen[name] = true
		columns << table.column(name)!
	}
	return columns
}

// A NULL component makes a UNIQUE or MATCH SIMPLE foreign key inapplicable.
pub fn sql_constraint_key(row TypedRowData, columns []ColumnDef) !(string, bool) {
	mut parts := []string{cap: columns.len}
	for column in columns {
		value := row.get(column.name)!
		if value is NullValue {
			return '', false
		}
		encoded := if value is string {
			if column.sql_temporal_kind != .none && column.sql_temporal_kind != .date {
				constraint_temporal_value(value, column)!.str().bytes()
			} else if column.sql_fixed_kind != .none {
				clean := if value.contains('.') {
					value.trim_right('0').trim_right('.')
				} else {
					value
				}
				(if clean == '-0' { '0' } else { clean }).bytes()
			} else if column.fixed_characters {
				value.trim_right(' ').bytes()
			} else {
				value.bytes()
			}
		} else if value is MarkdownRef {
			value.source_hash.bytes()
		} else if value is f64 {
			TypedValueEncoder.encode_value(ColumnValue(if value == 0 { f64(0) } else { value }), .f64_)!
		} else {
			TypedValueEncoder.encode_value(value, column.typ)!
		}
		parts << encoded.hex()
	}
	return parts.join('/'), true
}

fn constraint_temporal_value(value string, column ColumnDef) !i64 {
	column.validate_sql_temporal_value(value)!
	timestamp := column.sql_temporal_kind in [.timestamp, .timestamp_with_time_zone]
	zoned := column.sql_temporal_kind in [.time_with_time_zone, .timestamp_with_time_zone]
	start := if timestamp { 11 } else { 0 }
	mut seconds := i64(value[start..start + 2].int() * 3600 +
		value[start + 3..start + 5].int() * 60 + value[start + 6..start + 8].int())
	if timestamp {
		year := value[..4].int()
		previous := year - 1
		mut days := i64(previous * 365 + previous / 4 - previous / 100 + previous / 400)
		for month in 1 .. value[5..7].int() {
			days += time.days_in_month(month, year)!
		}
		days += value[8..10].int() - 1
		seconds += days * 86400
	}
	mut fraction := i64(0)
	mut end := start + 8
	if column.sql_temporal_precision > 0 {
		end += 1 + column.sql_temporal_precision
		fraction = value[start + 9..end].i64()
		for _ in column.sql_temporal_precision .. 6 {
			fraction *= 10
		}
	}
	if zoned {
		offset := value[end + 1..end + 3].int() * 3600 + value[end + 4..].int() * 60
		seconds -= if value[end] == `-` { -offset } else { offset }
	}
	return seconds * 1000000 + fraction
}

fn validate_sql_constraint_tree(tree Tree, specs map[string]TypedTableSpec, constraints map[string][]SQLConstraint) ! {
	if constraints.len == 0 || tree.root.cid == '' {
		return
	}
	mut rows := map[string]TableView{}
	for name, spec in specs {
		rows[name] = TableView.new(tree, spec.table.storage_name())
	}
	validate_sql_constraint_views(rows, specs, constraints)!
}

// Incremental constraint check for ordinary writes where existing rows were
// already valid before this write set.
fn validate_sql_constraint_writes(tree Tree, specs map[string]TypedTableSpec, constraints map[string][]SQLConstraint, writes []TypedWriteOp) ! {
	if constraints.len == 0 || tree.root.cid == '' || writes.len == 0 {
		return
	}
	mut mutated := map[string]bool{}
	mut put_keys := map[string][][]u8{}
	mut seen_keys := map[string]bool{}
	for op in writes {
		mutated[op.table_name] = true
		if !op.delete {
			seen_id := op.table_name + '\x00' + op.primary_key.bytestr()
			if seen_id !in seen_keys {
				seen_keys[seen_id] = true
				put_keys[op.table_name] << op.primary_key
			}
		}
	}
	mut name_order := constraints.keys()
	name_order.sort()
	for name in name_order {
		spec := specs[name] or { return error('missing SQL constraint table ${name}') }
		local_puts := put_keys[name] or { [][]u8{} }
		for constraint in constraints[name] {
			if constraint.check_expression != '' {
				if local_puts.len == 0 {
					continue
				}
				local_view := TableView.new(tree, spec.table.storage_name())
				validate_sql_check_keys(local_view, spec.table, constraint, local_puts)!
				continue
			}
			if constraint.is_unique() {
				if local_puts.len == 0 {
					continue
				}
				local_view := TableView.new(tree, spec.table.storage_name())
				columns := constraint_columns(spec.table, constraint.columns)!
				_ = constraint_keys(local_view, spec.table, columns, constraint.name)!
				continue
			}
			// Foreign key: check only if child received puts or parent was mutated.
			if local_puts.len == 0 && !mutated[constraint.referenced_table] {
				continue
			}
			local_view := TableView.new(tree, spec.table.storage_name())
			columns := constraint_columns(spec.table, constraint.columns)!
			parent := specs[constraint.referenced_table] or { return error('missing foreign key table') }
			parent_view := TableView.new(tree, parent.table.storage_name())
			parent_columns := constraint_columns(parent.table, constraint.referenced_columns)!
			parent_keys := constraint_keys(parent_view, parent.table, parent_columns, '${constraint.name} referenced key')!
			child_keys := constraint_keys(local_view, spec.table, columns, '')!
			for key in child_keys.keys() {
				if key !in parent_keys {
					return sql_constraint_error('23503', 'foreign key ${constraint.name} on ${name} has no matching row in ${parent.name()}')
				}
			}
		}
	}
}

fn validate_sql_constraint_views(rows map[string]TableView, specs map[string]TypedTableSpec, constraints map[string][]SQLConstraint) ! {
	mut name_order := constraints.keys()
	name_order.sort()
	for name in name_order {
		spec := specs[name] or { return error('missing SQL constraint table ${name}') }
		for constraint in constraints[name] {
			local_view := rows[name] or { return error('missing row view for ${name}') }
			if constraint.check_expression != '' {
				validate_sql_check_rows(local_view, spec.table, constraint)!
				continue
			}
			columns := constraint_columns(spec.table, constraint.columns)!
			if constraint.is_unique() {
				_ = constraint_keys(local_view, spec.table, columns, constraint.name)!
			} else {
				parent := specs[constraint.referenced_table] or { return error('missing foreign key table') }
				parent_view := rows[parent.name()] or { return error('missing foreign key row view') }
				parent_columns := constraint_columns(parent.table, constraint.referenced_columns)!
				parent_keys := constraint_keys(parent_view, parent.table, parent_columns, '${constraint.name} referenced key')!
				child_keys := constraint_keys(local_view, spec.table, columns, '')!
				for key in child_keys.keys() {
					if key !in parent_keys {
						return sql_constraint_error('23503', 'foreign key ${constraint.name} on ${name} has no matching row in ${parent.name()}')
					}
				}
			}
		}
	}
}

fn constraint_keys(view TableView, table TableDef, columns []ColumnDef, unique_constraint string) !map[string]bool {
	mut keys := map[string]bool{}
	if view.tree.root.cid == '' {
		return keys
	}
	codec := TypedRowCodec.new(table)
	mut cursor := view.raw_cursor([]u8{}, 0)!
	for {
		item := cursor.next() or {
			if err.msg() == 'iterator exhausted' {
				break
			}
			return err
		}
		key, applies := sql_constraint_key(codec.decode(item.value)!, columns)!
		if applies {
			if unique_constraint != '' && key in keys {
				return sql_constraint_error('23505', 'duplicate value for unique constraint ${unique_constraint} on ${table.name}')
			}
			keys[key] = true
		}
	}
	return keys
}

fn (mut repository PersistentRepository) validate_sql_constraint_publication(branch string, commit_cid string, current Repository, old_catalog []u8, updated_catalog []u8, row_writes []TypedWriteOp) ! {
	catalog := if updated_catalog.len > 0 { updated_catalog } else { old_catalog }
	if !catalog.bytestr().contains(sql_constraints_extension) {
		return
	}
	parsed := cached_catalog_from_data_readonly(catalog)!
	specs := parsed.catalog
	constraints := parsed.metadata.sql_table_constraints
	if constraints.len == 0 {
		return
	}
	if updated_catalog.len == 0 && row_writes.len > 0 && repository.validate_child_row_writes(commit_cid, row_writes, specs, constraints)! {
		return
	}
	if updated_catalog.len == 0 && row_writes.len > 0 {
		repository.validate_sql_constraint_commit_writes(commit_cid, row_writes, specs, constraints)!
		return
	}
	repository.validate_sql_constraint_commit(commit_cid, specs, constraints)!
	if updated_catalog.len == 0 {
		return
	}
	previous := cached_catalog_from_data_readonly(old_catalog)!.metadata
	if !sql_constraints_added(previous.sql_table_constraints, constraints) {
		return
	}
	// The catalog applies on every branch. Reject rather than accepting a
	// definition that an existing branch already violates. A newly advanced
	// head may not yet be in this writer's node store.
	for other, head in current.branches {
		if other == branch || head == '' || head == commit_cid {
			continue
		}
		if (repository.repo.branches[other] or { '' }) != head {
			return error_with_code('40001: branch ${other} changed during constraint validation', 40001)
		}
		repository.validate_sql_constraint_commit(head, specs, constraints)!
	}
}

// A checked catalog and branch head guarantee that unchanged rows remain
// valid. This fast path validates puts to one table with CHECK and/or outgoing
// foreign keys without loading full trees for unrelated tables.
fn (mut repository PersistentRepository) validate_child_row_writes(commit_cid string, writes []TypedWriteOp, specs map[string]TypedTableSpec, constraints map[string][]SQLConstraint) !bool {
	owner := writes[0].table_name
	if writes.any(it.delete || it.table_name != owner) {
		return false
	}
	outgoing := constraints[owner] or { return false }
	if outgoing.any(it.is_unique()) {
		return false
	}
	for _, definitions in constraints {
		if definitions.any(it.referenced_table == owner) {
			return false
		}
	}
	commit := repository.commit_store.get(commit_cid)!
	table := specs[owner]!.table
	row_root := typed_index_reader_row_root_cid(commit, table.storage_name(), commit.root_cid)
	codec := TypedRowCodec.new(table)
	mut rows := []TypedRowData{cap: writes.len}
	mut seen := map[string]bool{}
	for write in writes {
		key_id := write.primary_key.bytestr()
		if key_id in seen {
			continue
		}
		seen[key_id] = true
		item := Tree.lookup_in_byte_store(row_root, encode_table_row_key(table.storage_name(),
			write.primary_key), mut repository.node_store)!
		rows << codec.decode(item.value)!
	}
	for constraint in outgoing {
		if constraint.check_expression != '' {
			program := compile_sql_check(table, constraint)!
			columns := constraint.columns.map(table.column(it)!)
			for row in rows {
				validate_sql_check_row(program, table, constraint, columns, row)!
			}
			continue
		}
		columns := constraint_columns(table, constraint.columns)!
		parent := specs[constraint.referenced_table]!.table
		parent_keys := repository.child_write_parent_keys(commit, parent, constraint)!
		for row in rows {
			key, applies := sql_constraint_key(row, columns)!
			if applies && key !in parent_keys {
				return sql_constraint_error('23503', 'foreign key ${constraint.name} on ${table.name} has no matching row in ${parent.name}')
			}
		}
	}
	return true
}

fn (mut repository PersistentRepository) validate_sql_constraint_commit_writes(commit_cid string, writes []TypedWriteOp, specs map[string]TypedTableSpec, constraints map[string][]SQLConstraint) ! {
	if commit_cid == '' {
		return
	}
	commit := repository.commit_store.get(commit_cid)!
	if commit.root_cid == '' {
		return
	}
	mut mutated := map[string]bool{}
	mut put_keys := map[string][][]u8{}
	mut seen_keys := map[string]bool{}
	for op in writes {
		mutated[op.table_name] = true
		if !op.delete {
			seen_id := op.table_name + '\x00' + op.primary_key.bytestr()
			if seen_id !in seen_keys {
				seen_keys[seen_id] = true
				put_keys[op.table_name] << op.primary_key
			}
		}
	}
	mut trees := map[string]Tree{}
	mut name_order := constraints.keys()
	name_order.sort()
	for name in name_order {
		spec := specs[name] or { return error('missing SQL constraint table ${name}') }
		local_puts := put_keys[name] or { [][]u8{} }
		for constraint in constraints[name] {
			if constraint.check_expression != '' {
				if local_puts.len == 0 {
					continue
				}
				program := compile_sql_check(spec.table, constraint)!
				columns := constraint.columns.map(spec.table.column(it)!)
				row_root := typed_index_reader_row_root_cid(commit, spec.table.storage_name(), commit.root_cid)
				codec := TypedRowCodec.new(spec.table)
				for key in local_puts {
					item := Tree.lookup_in_byte_store(row_root, encode_table_row_key(spec.table.storage_name(),
						key), mut repository.node_store) or { continue }
					validate_sql_check_row(program, spec.table, constraint, columns, codec.decode(item.value)!)!
				}
				continue
			}
			if constraint.is_unique() {
				if local_puts.len == 0 {
					continue
				}
				root := typed_index_reader_row_root_cid(commit, spec.table.storage_name(), commit.root_cid)
				tree := trees[root] or {
					next := Tree.load(root, mut repository.node_store)!
					trees[root] = next
					next
				}
				local_view := TableView.new(tree, spec.table.storage_name())
				columns := constraint_columns(spec.table, constraint.columns)!
				_ = constraint_keys(local_view, spec.table, columns, constraint.name)!
				continue
			}
			if local_puts.len == 0 && !mutated[constraint.referenced_table] {
				continue
			}
			local_root := typed_index_reader_row_root_cid(commit, spec.table.storage_name(), commit.root_cid)
			local_tree := trees[local_root] or {
				next := Tree.load(local_root, mut repository.node_store)!
				trees[local_root] = next
				next
			}
			parent := specs[constraint.referenced_table] or { return error('missing foreign key table') }
			parent_root := typed_index_reader_row_root_cid(commit, parent.table.storage_name(), commit.root_cid)
			parent_tree := trees[parent_root] or {
				next := Tree.load(parent_root, mut repository.node_store)!
				trees[parent_root] = next
				next
			}
			local_view := TableView.new(local_tree, spec.table.storage_name())
			parent_view := TableView.new(parent_tree, parent.table.storage_name())
			columns := constraint_columns(spec.table, constraint.columns)!
			parent_columns := constraint_columns(parent.table, constraint.referenced_columns)!
			parent_keys := constraint_keys(parent_view, parent.table, parent_columns, '${constraint.name} referenced key')!
			child_keys := constraint_keys(local_view, spec.table, columns, '')!
			for key in child_keys.keys() {
				if key !in parent_keys {
					return sql_constraint_error('23503', 'foreign key ${constraint.name} on ${name} has no matching row in ${parent.name()}')
				}
			}
		}
	}
}

fn (mut repository PersistentRepository) child_write_parent_keys(commit Commit, parent TableDef, constraint SQLConstraint) !map[string]bool {
	root := typed_index_reader_row_root_cid(commit, parent.storage_name(), commit.root_cid)
	columns := constraint_columns(parent, constraint.referenced_columns)!
	codec := TypedRowCodec.new(parent)
	mut cursor := ByteStorePrefixCursor.new(root, database_table_row_prefix(parent.storage_name()), 0,
		mut repository.node_store)!
	mut keys := map[string]bool{}
	for {
		item, found := cursor.next(mut repository.node_store)!
		if !found {
			break
		}
		parent_key, present := sql_constraint_key(codec.decode(item.value)!, columns)!
		if present {
			keys[parent_key] = true
		}
	}
	return keys
}

fn sql_constraints_added(previous map[string][]SQLConstraint, next map[string][]SQLConstraint) bool {
	for owner, definitions in next {
		old := (previous[owner] or { []SQLConstraint{} }).map(json2.encode(it))
		if definitions.any(json2.encode(it) !in old) {
			return true
		}
	}
	return false
}

fn (mut repository PersistentRepository) validate_sql_constraint_commit(commit_cid string, specs map[string]TypedTableSpec, constraints map[string][]SQLConstraint) ! {
	if commit_cid == '' {
		return
	}
	commit := repository.commit_store.get(commit_cid)!
	if commit.root_cid == '' {
		return
	}
	mut affected := map[string]bool{}
	for name, definitions in constraints {
		affected[name] = true
		for constraint in definitions {
			if constraint.referenced_table != '' {
				affected[constraint.referenced_table] = true
			}
		}
	}
	mut trees := map[string]Tree{}
	mut rows := map[string]TableView{}
	for name in affected.keys() {
		spec := specs[name]!
		root := typed_index_reader_row_root_cid(commit, spec.table.storage_name(), commit.root_cid)
		tree := trees[root] or {
			next := Tree.load(root, mut repository.node_store)!
			trees[root] = next
			next
		}
		rows[name] = TableView.new(tree, spec.table.storage_name())
	}
	validate_sql_constraint_views(rows, specs, constraints)!
}

pub fn (mut session TransactionSession) stage_drop_sql_constraint(table string, name string, cascade bool) ! {
	existing := session.sql_constraints(table)
	remaining := existing.filter(it.name != name)
	if remaining.len == existing.len {
		return sql_constraint_error('42704', 'constraint ${name} does not exist on ${table}')
	}
	spec := session.table_spec(table)!
	mut next := session.sql_table_constraints.clone()
	next[table] = remaining
	for owner in next.keys() {
		mut kept := []SQLConstraint{}
		for constraint in next[owner] {
			if constraint.referenced_table == table
				&& !is_sql_candidate_key(spec.table, remaining, constraint.referenced_columns) {
				if !cascade {
					return sql_constraint_error('2BP01', 'constraint ${name} is referenced by ${owner}.${constraint.name}')
				}
				continue
			}
			kept << constraint
		}
		if kept.len == 0 {
			next.delete(owner)
		} else {
			next[owner] = kept
		}
	}
	validate_sql_constraint_catalog(next, session.working_set.tx.specs)!
	session.sql_table_constraints = next
	session.sql_constraints_dirty = true
}
