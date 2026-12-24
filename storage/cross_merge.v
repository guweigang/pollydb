module storage

import crypto.sha256
import encoding.base64
import json2
import time

pub struct CrossMergeRequest {
pub:
	source_head    string
	target_head    string
	source_catalog string
	target_catalog string
	base_head      string
	base_catalog   string
	base_schema    string
	schema         map[string]string
	rows           map[string]string
}

pub struct CrossMergeChange {
pub:
	key      string
	table    string
	field    string
	base     string
	local    string
	upstream string
	conflict bool
	allowed  []string
}

pub struct CrossMergePreview {
pub:
	base        string
	base_schema string
	schema      []CrossMergeChange
	rows        []CrossMergeChange
	blocked     string
}

struct CrossMergeCatalog {
	tables       map[string]TypedTableSpec
	projectors   map[string]AggregateProjectionDef
	capabilities map[string]MemoryCapabilityDef
	meta         CatalogMetadata
}

fn read_cross_merge_catalog(data []u8) !CrossMergeCatalog {
	tables, projectors, capabilities, meta := catalog_from_data(data)!
	return CrossMergeCatalog{tables, projectors, capabilities, meta}
}

fn cross_table_version(catalog CrossMergeCatalog, name string) []u8 {
	spec := catalog.tables[name] or { return []u8{} }
	return catalog_data({
		name: spec
	}, map[string]AggregateProjectionDef{},
		map[string]MemoryCapabilityDef{}, CatalogMetadata{
			sql_table_constraints: {
				name: catalog.meta.sql_table_constraints[name]
			}
		})
}

fn cross_definition(catalog CrossMergeCatalog, name string) string {
	spec := catalog.tables[name] or { return '' }
	mut fields := []string{}
	for column in spec.table.columns {
		data_type := match column.typ {
			.i64_ {
				if column.integer_bits == 16 {
					'SMALLINT'
				} else if column.integer_bits == 32 {
					'INTEGER'
				} else {
					'BIGINT'
				}
			}
			.string_ {
				if column.character_width > 0 {
					'VARCHAR(${column.character_width})'
				} else {
					'TEXT'
				}
			}
			.bool_ { 'BOOLEAN' }
			.blob_ { 'BLOB' }
			else { column.typ.str().trim_right('_').to_upper() }
		}
		fields << '${column.name} ${data_type}' + if column.nullable { '' } else { ' NOT NULL' }
	}
	for index in spec.indexes {
		columns := if index.key_columns.len > 0 { index.key_columns } else { [index.column] }
		fields << 'INDEX ${index.name} (${columns.join(', ')})'
	}
	for constraint in catalog.meta.sql_table_constraints[name] {
		fields << 'CONSTRAINT ${constraint.name} (${constraint.columns.join(', ')}) ${constraint.check_expression}'
	}
	return fields.join('\n') + '\nPRIMARY KEY (' + spec.table.primary_key.join(', ') + ')'
}

fn loses_independent_schema_change(base TypedTableSpec, chosen TypedTableSpec, other TypedTableSpec) bool {
	mut columns := map[string]bool{}
	for table in [base.table, chosen.table, other.table] {
		for column in table.columns {
			columns[column.name] = true
		}
	}
	for name in columns.keys() {
		bv := base.table.columns.filter(it.name == name)
		kept := chosen.table.columns.filter(it.name == name)
		dropped := other.table.columns.filter(it.name == name)
		if kept == bv && dropped != bv {
			return true
		}
	}
	mut indexes := map[string]bool{}
	for spec in [base, chosen, other] {
		for index in spec.indexes {
			indexes[index.name] = true
		}
	}
	for name in indexes.keys() {
		bv := base.indexes.filter(it.name == name)
		kept := chosen.indexes.filter(it.name == name)
		dropped := other.indexes.filter(it.name == name)
		if kept == bv && dropped != bv {
			return true
		}
	}
	return false
}

fn cross_base(mut source PersistentRepository, theirs Commit, mut target PersistentRepository, ours Commit) !Commit {
	mut commits := MemoryCommitStore{}
	for cid in collect_commit_lineage_cids(ours.cid, mut target.commit_store)! {
		commits.put(target.commit_store.get(cid)!)!
	}
	for cid in collect_commit_lineage_cids(theirs.cid, mut source.commit_store)! {
		if !commits.has(cid) {
			commits.put(source.commit_store.get(cid)!)!
		}
	}
	return target.repo.merge_base_commit(ours.cid, theirs.cid, mut commits)
}

fn cross_tree(commit Commit, mut repo PersistentRepository) ![]KVPair {
	if commit.root_cid == '' {
		return []KVPair{}
	}
	tree := Tree.load(commit.root_cid, mut repo.node_store)!
	if tree.root.item_count > 100_000 {
		return error_with_code('Too many records for one mixed review', 54000)
	}
	return tree.items()!
}

fn map_cross_rows(items []KVPair, from CrossMergeCatalog, chosen CrossMergeCatalog, common CrossMergeCatalog, base_items map[string][]u8, side string, mut conflicts []CrossMergeChange) ![]KVPair {
	mut by_storage := map[string]TypedTableSpec{}
	for spec in from.tables.values() {
		by_storage[spec.table.storage_name()] = spec
	}
	mut output := []KVPair{cap: items.len}
	for item in items {
		key := item.key.bytestr()
		// Secondary indexes are derived from the resolved rows.
		if key.starts_with(index_view_scope) || key.starts_with(legacy_index_scope) {
			continue
		}
		if !key.starts_with(table_view_scope) {
			output << item
			continue
		}
		storage_name, primary := key[table_view_scope.len..].split_once('|') or {
			return error('invalid table key')
		}
		before := by_storage[storage_name] or {
			// SQL DROP leaves historical rows in the tree. They must not
			// be treated as rows belonging to a replacement table.
			continue
		}
		after := chosen.tables[before.table.name] or {
			return error('a table with rows cannot be removed by a mixed schema merge')
		}
		if after.table.primary_key.len == 0 && (storage_name != after.table.storage_name() || before.table.primary_key != after.table.primary_key) {
			return error('table replacement or primary key migration requires a stable destination key')
		}
		ancestor := common.tables[before.table.name]
		ancestor_slots := cross_slots(ancestor.table)
		slots_before := cross_slots(before.table)
		slots_after := cross_slots(after.table)
		mapped_slots := ancestor.table.storage_name() == before.table.storage_name()
			&& ancestor.table.storage_name() == after.table.storage_name()
		row := TypedRowCodec.new(before.table).decode(item.value)!
		mut projected := TypedRowData.new()
		for column in before.table.columns {
			value := row.get(column.name)!
			slot := slots_before.index(column.name)
			name := if mapped_slots && slot >= 0 && slot < ancestor_slots.len {
				slots_after[slot] or { '' }
			} else {
				column.name
			}
			if !after.table.has_column(name) || after.table.column(name)!.typ != column.typ {
				if side != '' && value !is NullValue {
					mut base_value := ColumnValue(NullValue{})
					if base_spec := common.tables[before.table.name] {
						if base_raw := base_items[key] {
							if base_col := base_spec.table.column(column.name) {
								if base_col.typ == column.typ {
									base_value = TypedRowCodec.new(base_spec.table).decode(base_raw)!.get(column.name)!
								}
							}
						}
					}
					if !equal_cross_value(base_value, value, column)! {
						keep_schema := if side == 'SOURCE' { 'TARGET' } else { 'SOURCE' }
						conflicts << CrossMergeChange{
							key:      item.key.hex() + ':' + column.name.bytes().hex() + ':' + side
							table:    before.table.name
							field:    column.name
							base:     cross_value_summary(base_value)
							local:    if side == 'TARGET' { cross_value_summary(value) } else { '' }
							upstream: if side == 'SOURCE' { cross_value_summary(value) } else { '' }
							conflict: true
							allowed:  [keep_schema]
						}
					}
				}
				continue
			}
			projected.set(name, value)
		}
		for column in after.table.columns {
			if !projected.has(column.name) {
				if value := after.table.sql_layout.missing[column.name] {
					projected.set(column.name, TypedValueEncoder.decode_value(value, column.typ)!)
				}
			}
		}
		rekey := ancestor.table.storage_name() != after.table.storage_name()
			|| ancestor.table.primary_key != after.table.primary_key
			|| storage_name != after.table.storage_name() || before.table.primary_key != after.table.primary_key
		new_key := if !rekey || after.table.primary_key.len == 0 {
			primary.bytes()
		} else {
			sql_primary_key(after.table, projected)!
		}
		if before.table.primary_key != after.table.primary_key && side != '' && ancestor.table.primary_key == before.table.primary_key {
			if raw := base_items[key] {
				old := TypedRowCodec.new(ancestor.table).decode(raw)!
				if after.table.primary_key.all(old.has(it)) && sql_primary_key(after.table, old)! != new_key {
					return error('a changed primary-key value also has changes under its old identity')
				}
			}
		}
		output << KVPair{
			key:   database_table_row_key(after.table.storage_name(), new_key)
			value: TypedRowCodec.new(after.table).encode(projected)!
		}
	}
	return sorted_pairs(output)
}

fn cross_row_summary(data []u8, key string, catalog CrossMergeCatalog) string {
	if data.len == 0 { return '' }
	for spec in catalog.tables.values() {
		if key.starts_with(database_table_row_prefix(spec.table.storage_name()).bytestr()) {
			row := TypedRowCodec.new(spec.table).decode(data) or { break }
			mut values := map[string]json2.Any{}
			for name, value in row.fields() {
				values[name] = column_value_to_json_any(value) or { json2.Any('[binary value]') }
			}
			return cross_display_value(json2.encode(values))
		}
	}
	return '[${data.len} bytes]'
}

fn equal_cross_value(a ColumnValue, b ColumnValue, column ColumnDef) !bool {
	if a is NullValue || b is NullValue { return a is NullValue && b is NullValue }
	return TypedValueEncoder.encode_value(a, column.typ)! == TypedValueEncoder.encode_value(b, column.typ)!
}

fn cross_display_value(value string) string {
	if value.len <= 800 { return value }
	runes := value.runes()
	return if runes.len > 800 { runes[..800].string() + '…' } else { value }
}

fn cross_value_summary(value ColumnValue) string {
	json := column_value_to_json_any(value) or { return '[binary value]' }
	return cross_display_value(json2.encode(json))
}

fn merge_cross_fields(conflict MergeConflict, spec TypedTableSpec, choices map[string]string, mut rows []CrossMergeChange) !KVPair {
	codec := TypedRowCodec.new(spec.table)
	base := codec.decode(conflict.base)!
	local := codec.decode(conflict.ours)!
	upstream := codec.decode(conflict.theirs)!
	mut picked := TypedRowData.new()
	for col in spec.table.columns {
		b := base.get(col.name)!
		l := local.get(col.name)!
		r := upstream.get(col.name)!
		mut value := l
		if !equal_cross_value(l, r, col)! {
			if equal_cross_value(l, b, col)! {
				value = r
			} else if !equal_cross_value(r, b, col)! {
				key := conflict.key.hex() + ':' + col.name.bytes().hex()
				rows << CrossMergeChange{
					key:      key
					table:    spec.table.name
					field:    col.name
					base:     cross_value_summary(b)
					local:    cross_value_summary(l)
					upstream: cross_value_summary(r)
					conflict: true
				}
				if choices[key] == 'SOURCE' { value = r }
			}
		}
		picked.set(col.name, value)
	}
	return KVPair{ key: conflict.key, value: codec.encode(picked)! }
}

struct CrossMergeResult {
	preview      CrossMergePreview
	items        []KVPair
	catalog      []u8
	incoming     []u8
	existing     []u8
	base_catalog []u8
	base         Commit
	theirs       Commit
	ours         Commit
}

fn plan_cross_merge(mut source PersistentRepository, source_branch string, mut target PersistentRepository, target_branch string, request CrossMergeRequest) !CrossMergeResult {
	theirs := source.checkout(source_branch)!
	ours := target.checkout(target_branch)!
	if theirs.cid != request.source_head || ours.cid != request.target_head {
		return error_with_code('sync heads changed', 40001)
	}
	incoming := sync_repository_catalog(source, Branch{ name: source_branch, commit_cid: theirs.cid })!
	existing := sync_repository_catalog(target, Branch{ name: target_branch, commit_cid: ours.cid })!
	if sha256.hexhash(incoming.bytestr()) != request.source_catalog || sha256.hexhash(existing.bytestr()) != request.target_catalog {
		return error_with_code('sync catalogs changed', 40001)
	}
	base := cross_base(mut source, theirs, mut target, ours)!
	mut original := if base.cid == request.base_head && request.base_catalog != '' {
		base64.decode(request.base_catalog)
	} else if base.cid == ours.cid {
		existing
	} else if base.cid == theirs.cid {
		incoming
	} else {
		[]u8{}
	}
	if original.len == 0 {
		a := source.catalog_at_publication(base.cid) or {
			return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, blocked: err.msg() } }
		}
		b := target.catalog_at_publication(base.cid) or {
			return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, blocked: err.msg() } }
		}
		original = unique_catalog_version(a, b) or {
			return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, blocked: err.msg() } }
		}
		if original.len == 0 {
			history_a := source.merged_history_catalog(base.cid, true)!
			history_b := target.merged_history_catalog(base.cid, true)!
			original = unique_catalog_version(history_a, history_b) or {
				return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, blocked: err.msg() } }
			}
		}
	}
	if original.len == 0 {
		return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, blocked: 'Base schema is unavailable' } }
	}
	b := read_cross_merge_catalog(original)!
	l := read_cross_merge_catalog(existing)!
	r := read_cross_merge_catalog(incoming)!
	// Sequence counters and non-table catalog objects need separate merge
	// support. Keep the original path for transfers that can adopt one side.
	for c in [b, l, r] {
		if c.meta.sql_sequences.len > 0 || c.meta.sql_views.len > 0 || c.projectors.len > 0 || c.capabilities.len > 0
			|| c.tables.values().any(it.table.columns.any(it.aggregate != .none)) {
			return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, blocked: 'Unsupported catalog objects' } }
		}
	}
	mut schema_names := l.meta.sql_schemas.clone()
	for name in b.meta.sql_schemas.keys() {
		if name !in r.meta.sql_schemas { schema_names.delete(name) }
	}
	for name in r.meta.sql_schemas.keys() {
		if name !in b.meta.sql_schemas { schema_names[name] = true }
	}
	mut retired := l.meta.retired_table_names.clone()
	for name in r.meta.retired_table_names.keys() {
		retired[name] = true
	}
	mut nameset := map[string]bool{}
	for c in [b, l, r] {
		for name in c.tables.keys() { nameset[name] = true }
	}
	mut names := nameset.keys()
	names.sort()
	mut schema := []CrossMergeChange{}
	mut specs := map[string]TypedTableSpec{}
	mut constraints := map[string][]SQLConstraint{}
	mut unresolved := false
	mut schema_blocked := ''
	for name in names {
		bv := cross_table_version(b, name)
		lv := cross_table_version(l, name)
		rv := cross_table_version(r, name)
		if lv != rv && lv != bv && rv != bv {
			columns := merge_cross_columns(name, b, l, r, request.schema, mut schema)!
			if columns.supported {
				if columns.unresolved {
					unresolved = true
				} else {
					specs[name] = columns.spec
					if columns.constraints.len > 0 { constraints[name] = columns.constraints }
				}
				continue
			}
		}
		mut side := 'TARGET'
		if lv != rv {
			conflict := lv != bv && rv != bv
			schema << CrossMergeChange{
				key:      name
				table:    name
				base:     cross_definition(b, name)
				local:    cross_definition(l, name)
				upstream: cross_definition(r, name)
				conflict: conflict
			}
			if conflict {
				side = request.schema[name]
				if side !in ['TARGET', 'SOURCE'] { unresolved = true }
			} else if lv == bv {
				side = 'SOURCE'
			}
		}
		c := if side == 'SOURCE' { r } else { l }
		if lv != rv && lv != bv && rv != bv && side in ['TARGET', 'SOURCE'] {
			other := if side == 'SOURCE' { l } else { r }
			old_constraints := b.meta.sql_table_constraints[name]
			kept_constraints := c.meta.sql_table_constraints[name]
			if loses_independent_schema_change(b.tables[name], c.tables[name], other.tables[name])
				|| (kept_constraints == old_constraints && other.meta.sql_table_constraints[name] != old_constraints) {
				schema_blocked = 'The schema choice would drop other changes to table ${name}'
			}
		}
		if spec := c.tables[name] {
			specs[name] = spec
			if name in c.meta.sql_table_constraints {
				constraints[name] = c.meta.sql_table_constraints[name]
			}
		}
	}
	if unresolved {
		return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, schema: schema } }
	}
	if schema_blocked != '' {
		return CrossMergeResult{
			preview: CrossMergePreview{
				base:    base.cid
				schema:  schema
				blocked: schema_blocked
			}
		}
	}
	meta := CatalogMetadata{
		...l.meta
		sql_schemas:           schema_names
		sql_table_constraints: constraints
		retired_table_names:   retired
	}
	validate_sql_table_names(specs, schema_names)!
	selected := CrossMergeCatalog{ tables: specs, meta: meta }
	base_items := cross_tree(base, mut target)!
	mut base_values := map[string][]u8{}
	for item in base_items { base_values[item.key.bytestr()] = item.value }
	mut rows := []CrossMergeChange{}
	base_rows := map_cross_rows(base_items, b, selected, b, base_values, '', mut rows) or {
		return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, schema: schema, blocked: err.msg() } }
	}
	local_rows := map_cross_rows(cross_tree(ours, mut target)!, l, selected, b, base_values, 'TARGET', mut rows) or {
		return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, schema: schema, blocked: err.msg() } }
	}
	upstream_rows := map_cross_rows(cross_tree(theirs, mut source)!, r, selected, b, base_values, 'SOURCE', mut rows) or {
		return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, schema: schema, blocked: err.msg() } }
	}
	merged := merge_item_slices(base_rows, local_rows, upstream_rows)!
	mut result := merged.items.clone()
	for conflict in merged.conflicts {
		key := conflict.key.hex()
		physical := conflict.key.bytestr()
		mut table := ''
		for name, spec in specs {
			if physical.starts_with(database_table_row_prefix(spec.table.storage_name()).bytestr()) {
				table = name
				break
			}
		}
		if table in specs && conflict.base.len > 0 && conflict.ours.len > 0 && conflict.theirs.len > 0 {
			result << merge_cross_fields(conflict, specs[table], request.rows, mut rows)!
			continue
		}
		rows << CrossMergeChange{
			key:      key
			table:    table
			base:     cross_row_summary(conflict.base, physical, selected)
			local:    cross_row_summary(conflict.ours, physical, selected)
			upstream: cross_row_summary(conflict.theirs, physical, selected)
			conflict: true
		}
		side := request.rows[key]
		if side in ['TARGET', 'SOURCE'] {
			val := if side == 'SOURCE' { conflict.theirs } else { conflict.ours }
			if val.len > 0 { result << KVPair{ key: conflict.key, value: val } }
		}
	}
	if rows.len > 256 {
		return CrossMergeResult{ preview: CrossMergePreview{ base: base.cid, schema: schema, blocked: 'Too many conflicts for one review' } }
	}
	return CrossMergeResult{
		preview:      CrossMergePreview{ base: base.cid, base_schema: sha256.hexhash(original.bytestr()), schema: schema, rows: rows }
		items:        result
		catalog:      catalog_data(specs, l.projectors, l.capabilities, meta)
		incoming:     incoming
		existing:     existing
		base:         base
		base_catalog: original
		theirs:       theirs
		ours:         ours
	}
}

pub fn preview_cross_merge(mut source PersistentRepository, mut target PersistentRepository, input string) !string {
	request := json2.decode[CrossMergeRequest](input)!
	plan := plan_cross_merge(mut source, 'main', mut target, 'main', request)!
	return json2.encode(plan.preview)
}

fn apply_cross_merge(mut source PersistentRepository, source_branch string, mut target PersistentRepository, target_branch string, input string) !Branch {
	request := json2.decode[CrossMergeRequest](input)!
	plan := plan_cross_merge(mut source, source_branch, mut target, target_branch, request)!
	if plan.preview.blocked != '' { return error_with_code(plan.preview.blocked, 55000) }
	if plan.catalog.len > 0 && request.base_schema != plan.preview.base_schema {
		return error_with_code('base schema changed since preview', 40001)
	}
	if plan.catalog.len == 0 || request.rows.len != plan.preview.rows.len
		|| plan.preview.rows.any(request.rows[it.key] !in ['TARGET', 'SOURCE'] || (it.allowed.len > 0 && request.rows[it.key] !in it.allowed)) {
		return error_with_code('unresolved cross-database conflicts', 23000)
	}
	session := SyncSession.for_commit(SyncRequest{ branch_name: target_branch, local_root_hash: plan.theirs.root_cid },
		plan.ours.cid, plan.theirs.cid)
	offer := session.offer(mut source.commit_store)!
	exchange := full_sync_exchange_for_offer(mut source, offer)!
	mut pins := BlobPins{}
	defer { pins.release() }
	sync_local_sidecars(repository_root_dir_from_metadata_path(source.path),
		repository_root_dir_from_metadata_path(target.path), exchange, mut pins)!
	import_sync_exchange_objects(mut target, exchange)!
	cfg := ChunkConfig.default()
	tree := if plan.items.len == 0 { Tree{} } else { Tree.build(plan.items, cfg)! }
	chosen := read_cross_merge_catalog(plan.catalog)!
	normalized := rebuild_typed_indexes_for_specs(tree, chosen.tables.values(), cfg)!
	history := build_merge_catalog_history(plan.base, plan.base_catalog, plan.ours, plan.existing, plan.theirs, plan.incoming, cfg)!
	target.node_store.put_tree(history)!
	next := Snapshot.new_with_virtual_roots(normalized, [plan.ours.cid, plan.theirs.cid], CommitMeta{
		author:    'pollydb'
		message:   'Merge upstream schema and data [upstream-schema:${plan.theirs.cid}:${request.source_catalog}]'
		timestamp: time.now().unix()
	}, [VirtualRootRef{ name: catalog_history_root, root_cid: history.root.cid, source_data_root_cid: normalized.root.cid, fresh: true }])
	next.persist_to_persistent(mut target.node_store, mut target.commit_store)!
	if sync_repository_catalog(source, Branch{ name: source_branch, commit_cid: plan.theirs.cid })! != plan.incoming {
		return error_with_code('source catalog changed during synchronization', 40001)
	}
	enable_merged_catalog_history(repository_root_dir_from_metadata_path(target.path))!
	return target.publish_branch_head(target_branch, plan.ours.cid, next.commit.cid, CatalogPublication{
		expected:      plan.existing
		updated:       plan.catalog
		single_branch: true
	})
}
