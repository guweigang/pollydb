module pollysql

import core
import crypto.rand
import crypto.sha256
import encoding.hex
import os
import storage
import sync
import time
import vsql

@[heap]
struct PollyBackend {
	managed_authorization bool
	actor                 string
	default_branch        string
	local                 ?&storage.MemoryDatabase
mut:
	root_dir       string
	s3_repository  ?storage.S3MountedRepository
	s3_snapshot    ?storage.S3RepositorySnapshot
	s3_cache_root  string
	s3_checkout    string
	connection     &vsql.Connection = unsafe { nil }
	branch         string
	db             storage.PersistentDatabase
	tx             storage.TransactionSession
	read_session   storage.DatabaseSession
	shared_snapshot ?&PollyReadSnapshot
	blob_pins      storage.BlobPins
	active         bool
	read_only      bool
	isolation      vsql.TransactionIsolationLevel
	lock_owner_id  u64
	read_head      string
	branch_change  ?vsql.BranchChange
	sequence_used  bool
	commit_message ?string
	primary_proof PrimaryLookup
	savepoints []PollySavepoint
}

struct PollySavepoint {
	tx storage.TransactionSession
	branch_change ?vsql.BranchChange
	commit_message ?string
}

fn (mut backend PollyBackend) create_savepoint() {
	backend.savepoints << PollySavepoint{
		tx: backend.tx.snapshot_for_savepoint()
		branch_change: backend.branch_change
		commit_message: backend.commit_message
	}
}

fn (mut backend PollyBackend) restore_savepoint(index int) {
	point := backend.savepoints[index]
	backend.tx = point.tx.snapshot_for_savepoint()
	backend.branch_change = point.branch_change
	backend.commit_message = point.commit_message
	backend.discard_savepoints(index + 1)
}

fn (mut backend PollyBackend) discard_savepoints(index int) {
	backend.savepoints = backend.savepoints[..index].clone()
}

// open runs vsql against typed tables in an existing PollyDB branch.
pub fn open(root_dir string, default_branch string, branch string) !&vsql.Connection {
	return open_repository(root_dir, default_branch, branch, '', false)
}

pub fn open_managed(root_dir string, default_branch string, branch string, actor string) !&vsql.Connection {
	return open_repository(root_dir, default_branch, branch, actor, true)
}

fn open_repository(root_dir string, default_branch string, branch string, actor string, managed_authorization bool) !&vsql.Connection {
	mut backend := open_repository_backend(root_dir, default_branch, branch, actor,
		managed_authorization)!
	return open_sql_backend(mut backend)
}

pub fn open_s3(mut repository storage.S3MountedRepository, actor string) !&vsql.Connection {
	snapshot, root := repository.refresh(none)!
	branch := snapshot.manifest.default_branch
	mut backend := open_repository_backend(root, branch, branch, actor, actor != '')!
	backend.s3_repository = repository
	backend.s3_snapshot = snapshot
	backend.s3_cache_root = root
	return open_sql_backend(mut backend)
}

fn open_repository_backend(root_dir string, default_branch string, branch string, actor string, managed_authorization bool) !&PollyBackend {
	mut backend := &PollyBackend{
		root_dir:              os.real_path(root_dir)
		actor:                 actor
		managed_authorization: managed_authorization
		default_branch:        default_branch
		branch:                branch
	}
	mut guard := backend.acquire_storage()!
	defer {
		guard.release()
	}
	mut db := storage.PersistentDatabase.open_with_journal(backend.root_dir, default_branch)!
	defer {
		db.close_without_checkpoint()
	}
	db.branch(branch)!
	return backend
}

fn (backend PollyBackend) acquire_storage() !storage.RepositoryIoGuard {
	return storage.acquire_repository_sql_io(backend.root_dir)
}

fn (mut backend PollyBackend) begin() ! {
	backend.begin_access(false)!
}

fn (mut backend PollyBackend) begin_read() ! {
	if backend.local == none && backend.s3_repository == none {
		backend.db = storage.PersistentDatabase.open_catalog_snapshot(backend.root_dir,
			backend.default_branch)!
		backend.active = true
		backend.read_only = true
		backend.open_session() or {
			backend.rollback()
			return err
		}
		return
	}
	backend.begin_access(true)!
}

// Keep a private transaction session for savepoints and exported snapshots.
// Read the durable journal overlay without forcing a checkpoint on each BEGIN.
fn (mut backend PollyBackend) begin_read_only_transaction() ! {
	if backend.local != none || backend.s3_repository != none {
		return backend.begin()
	}
	backend.db = storage.PersistentDatabase.open_catalog_snapshot(backend.root_dir, backend.default_branch)!
	backend.active = true
	backend.open_session() or {
		backend.rollback()
		return err
	}
}

fn (mut backend PollyBackend) begin_access(read_only bool) ! {
	if mut database := backend.local {
		backend.tx = database.begin(backend.branch)!
		backend.active = true
		return
	}
	backend.refresh_s3_snapshot()!
	if repository := backend.s3_repository {
		if !read_only {
			backend.s3_checkout = repository.checkout(backend.root_dir)!
			backend.root_dir = backend.s3_checkout
		}
	}
	backend.begin_repository_access(read_only) or {
		backend.rollback()
		return err
	}
}

fn (mut backend PollyBackend) refresh_s3_snapshot() ! {
	if mut repository := backend.s3_repository {
		snapshot, root := repository.refresh(backend.s3_snapshot)!
		backend.s3_snapshot = snapshot
		backend.s3_cache_root = root
		backend.root_dir = root
	}
}

fn (mut backend PollyBackend) begin_repository_access(read_only bool) ! {
	mut guard := backend.acquire_storage()!
	defer {
		guard.release()
	}
	backend.db = if backend.s3_repository == none {
		storage.PersistentDatabase.open_with_journal(backend.root_dir, backend.default_branch)!
	} else {
		storage.open_database(backend.root_dir, backend.default_branch)!
	}
	backend.active = true
	backend.read_only = read_only
	backend.open_session()!
}

// Catalog queries read durable metadata without replaying the checkpoint
// journal or creating a writable working set for a local repository.
fn (mut backend PollyBackend) begin_catalog_snapshot() ! {
	if backend.local != none {
		return backend.begin_read()
	}
	backend.refresh_s3_snapshot()!
	backend.db = if backend.s3_repository != none {
		storage.PersistentDatabase.open_published(backend.root_dir, backend.default_branch)!
	} else {
		storage.PersistentDatabase.open_catalog_snapshot(backend.root_dir, backend.default_branch)!
	}
	backend.active = true
	backend.read_only = true
	backend.open_session() or {
		backend.rollback()
		return err
	}
}

fn (mut backend PollyBackend) open_session() ! {
	branch := backend.db.branch(backend.branch)!
	session := backend.db.open_session(backend.branch)!
	if backend.read_only {
		backend.read_session = session
		backend.read_head = branch.commit_cid
	} else {
		backend.tx = session.begin_working_set(mut backend.db)!
	}
}

fn (mut backend PollyBackend) set_isolation_level(level vsql.TransactionIsolationLevel) {
	backend.isolation = level
}

fn (mut backend PollyBackend) rollback() {
	backend.release_row_locks(false)
	backend.blob_pins.release()
	if backend.active {
		if backend.local == none {
			backend.db.close_without_checkpoint()
		}
		backend.active = false
		backend.read_only = false
		backend.isolation = .read_committed
		backend.read_head = ''
		backend.branch_change = none
		backend.sequence_used = false
		backend.commit_message = none
		backend.savepoints.clear()
		backend.tx = storage.TransactionSession{}
		backend.read_session = storage.DatabaseSession{}
		backend.shared_snapshot = none
	}
	if backend.s3_checkout != '' {
		os.rmdir_all(backend.s3_checkout) or {}
		backend.s3_checkout = ''
		backend.root_dir = backend.s3_cache_root
	}
}

fn (backend PollyBackend) pg_implicit_transaction_unchanged() bool {
	return backend.branch_change == none && backend.commit_message == none && !backend.sequence_used
		&& !backend.tx.has_changes()
}

fn (mut backend PollyBackend) commit() ! {
	if change := backend.branch_change {
		backend.publish_branch_change(change)!
		backend.publish_s3_checkout(map[string][]u8{})!
		if change.action == .rename && backend.branch == change.source {
			backend.branch = change.target
		}
		backend.release_row_locks(true)
		backend.rollback()
		return
	}
	if !backend.tx.has_changes() {
		backend.release_row_locks(false)
		backend.rollback()
		return
	}
	if mut database := backend.local {
		database.commit(backend.tx)!
		backend.release_row_locks(true)
		backend.rollback()
		return
	}
	checks := backend.tx.sql_sequence_counter_checks().clone()
	backend.commit_repository()!
	backend.publish_s3_checkout(checks)!
	backend.release_row_locks(true)
	backend.rollback()
}

fn (mut backend PollyBackend) publish_s3_checkout(checks map[string][]u8) ! {
	if mut repository := backend.s3_repository {
		snapshot := backend.s3_snapshot or { return error('missing S3 transaction snapshot') }
		repository.publish_checkout(backend.s3_checkout, snapshot, checks) or { return s3_sql_error(err) }
	}
}

fn s3_sql_error(err IError) IError {
	return match err.code() {
		40001 { error_with_code(err.msg(), vsql.sqlstate_to_int('40001')) }
		40003 { error_with_code(err.msg(), vsql.sqlstate_to_int('40003')) }
		else { err }
	}
}

fn (mut backend PollyBackend) commit_repository() ! {
	mut guard := backend.acquire_storage()!
	defer {
		guard.release()
	}
	mut current := if backend.s3_repository == none {
		storage.PersistentDatabase.open_with_journal(backend.root_dir, backend.default_branch)!
	} else {
		storage.open_database(backend.root_dir, backend.default_branch)!
	}
	defer {
		current.close_without_checkpoint()
	}
	pre_root := backend.tx.transaction().current_tree().root.cid
	had_proof := backend.primary_proof.matches(pre_root, backend.primary_proof.table)
	proved_table := backend.primary_proof.table
	committed := backend.tx.commit(mut current, storage.CommitMeta{
		author:    if backend.actor == '' { 'sql' } else { backend.actor }
		message:   backend.commit_message or { 'SQL transaction' }
		timestamp: time.now().unix()
	})!
	if had_proof {
		committed_root := committed.update.snapshot.tree.root.cid
		if committed_root != '' {
			backend.remember_primary_proof(committed_root, proved_table)
		}
	}
}

@[heap]
struct CachedSqlTables {
	revision []u8
	tables   []vsql.Table
}

@[heap]
struct SqlTablesCache {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	entries core.FifoCache[&CachedSqlTables] = core.FifoCache[&CachedSqlTables]{
		capacity: 16
	}
}

const sql_tables_cache = &SqlTablesCache{}

fn cached_sql_tables(revision []u8, catalog TypedCatalog) ![]vsql.Table {
	if revision.len == 0 {
		return sql_tables(catalog)
	}
	key := sha256.sum(revision).hex()
	{
		mut cache := sql_tables_cache
		mut mutex := cache.mutex
		mutex.@lock()
		if entry := cache.entries.get(key) {
			if entry.revision == revision {
				tables := entry.tables.clone()
				mutex.unlock()
				return tables
			}
		}
		mutex.unlock()
	}
	tables := sql_tables(catalog)!
	entry := &CachedSqlTables{
		revision: revision.clone()
		tables:   tables
	}
	mut cache := sql_tables_cache
	mut mutex := cache.mutex
	mutex.@lock()
	cache.entries.put(key, entry)
	mutex.unlock()
	return tables.clone()
}

fn (backend PollyBackend) tables() ![]vsql.Table {
	if backend.active {
		if backend.local != none {
			return sql_tables(backend.tx)!
		}
		return if backend.read_only {
			cached_sql_tables(backend.db.catalog_revision_bytes(), backend.db)!
		} else {
			cached_sql_tables(backend.tx.unchanged_catalog_revision_bytes(), backend.tx)!
		}
	}
	if mut database := backend.local {
		return sql_tables(database.begin(backend.branch)!)
	}
	if backend.s3_repository == none {
		mut db := storage.PersistentDatabase.open_catalog_snapshot(backend.root_dir,
			backend.default_branch)!
		defer {
			db.close_without_checkpoint()
		}
		return cached_sql_tables(db.catalog_revision_bytes(), db)
	}
	mut guard := backend.acquire_storage()!
	defer {
		guard.release()
	}
	mut db := storage.open_database(backend.root_dir, backend.default_branch)!
	defer {
		db.close_without_checkpoint()
	}
	return cached_sql_tables(db.catalog_revision_bytes(), db)
}

fn (backend PollyBackend) schema_names() ![]string {
	if backend.active {
		return if backend.read_only {
			backend.db.sql_schema_names()
		} else {
			backend.tx.sql_schema_names()
		}
	}
	if mut database := backend.local {
		return database.begin(backend.branch)!.sql_schema_names()
	}
	if backend.s3_repository == none {
		mut db := storage.PersistentDatabase.open_catalog_snapshot(backend.root_dir,
			backend.default_branch)!
		defer {
			db.close_without_checkpoint()
		}
		return db.sql_schema_names()
	}
	mut guard := backend.acquire_storage()!
	defer {
		guard.release()
	}
	mut db := storage.open_database(backend.root_dir, backend.default_branch)!
	defer {
		db.close_without_checkpoint()
	}
	return db.sql_schema_names()
}

fn (mut backend PollyBackend) create_schema(name string) ! {
	backend.tx.stage_sql_schema(name)!
}

fn (mut backend PollyBackend) drop_schema(name string, cascade bool) ! {
	backend.tx.stage_drop_sql_schema(backend.db, name, cascade) or {
		return error_with_code('2BP01: ${err.msg()}', vsql.sqlstate_to_int('2BP01'))
	}
}

interface TypedCatalog {
	table_names() []string
	table_spec(name string) !storage.TypedTableSpec
}

fn sql_table_specs(catalog TypedCatalog) !([]storage.TypedTableSpec, []string) {
	names := catalog.table_names()
	mut specs := []storage.TypedTableSpec{cap: names.len}
	mut public_names := []string{cap: names.len}
	for name in names {
		if name == storage.s3_endpoint_table_name {
			continue
		}
		spec := catalog.table_spec(name)!
		specs << spec
		schema, entity := spec.table.sql_name()
		if entity == '' {
			public_names << name
		} else if schema == vsql.default_schema_name {
			public_names << entity
		}
	}
	return specs, public_names
}

fn sql_table_name(spec storage.TypedTableSpec, public_names []string) vsql.Identifier {
	schema, entity := spec.table.sql_name()
	return vsql.Identifier{
		catalog_name: 'POLLYDB'
		schema_name:  if schema == '' { vsql.default_schema_name } else { schema }
		entity_name:  if entity == '' { sql_name(spec.name(), public_names) } else { entity }
	}
}

fn sql_tables(catalog TypedCatalog) ![]vsql.Table {
	specs, public_names := sql_table_specs(catalog)!
	return sql_tables_from_specs(specs, public_names)
}

fn sql_tables_from_specs(specs []storage.TypedTableSpec, public_names []string) []vsql.Table {
	mut tables := []vsql.Table{cap: specs.len}
	for spec in specs {
		name := sql_table_name(spec, public_names)
		column_names := sql_column_names(spec)
		mut by_native := map[string]string{}
		mut columns := []vsql.Column{cap: column_names.len}
		for i, col in spec.table.columns {
			by_native[col.name] = column_names[i]
			columns << vsql.Column{
				name:     vsql.Identifier{
					...name
					sub_entity_name: column_names[i]
				}
				typ:      col.sql_type()
				not_null: !col.nullable
			}
		}
		tables << vsql.Table{
			name:        name
			columns:     columns
			primary_key: spec.table.primary_key.map(by_native[it])
			primary_key_name: spec.table.sql_primary_constraint_name()
		}
	}
	return tables
}

fn sql_column_names(spec storage.TypedTableSpec) []string {
	aliases := spec.table.sql_column_aliases()
	if aliases.len > 0 {
		return aliases
	}
	names := spec.table.columns.map(it.name)
	_, explicit_entity := spec.table.sql_name()
	return if explicit_entity == '' { names.map(sql_name(it, names)) } else { names }
}

// Lowercase names are available as conventional unquoted SQL identifiers.
// Preserve mixed case, and preserve distinct names when case variants coexist.
fn sql_name(name string, names []string) string {
	upper := name.to_upper()
	if name == name.to_lower() && !names.any(it != name && it.to_upper() == upper) {
		return upper
	}
	return name
}

fn (backend PollyBackend) spec(table vsql.Table) !storage.TypedTableSpec {
	specs, public_names := if backend.read_only {
		sql_table_specs(backend.db)!
	} else {
		sql_table_specs(backend.tx)!
	}
	for spec in specs {
		name := sql_table_name(spec, public_names)
		if name.schema_name == table.name.schema_name && name.entity_name == table.name.entity_name {
			return spec
		}
	}
	return error('PollyDB table missing: ${table.name.entity_name}')
}

fn (backend PollyBackend) sql_value(value storage.ColumnValue, column storage.ColumnDef) !vsql.Value {
	if value is storage.BlobRef {
		return stored_blob(backend.db.blob_store(),value)!
	}
	if value is storage.MarkdownRef {
		return vsql.new_varchar_value(backend.db.load_markdown(value)!)
	}
	return column.sql_scalar_value(value)
}

fn (mut backend PollyBackend) storage_value(value vsql.Value, column storage.ColumnDef) !storage.ColumnValue {
	if value.is_null {
		return storage.NullValue{}
	}
	if column.sql_fixed_kind != .none {
		fixed := value.as_fixed_point(column.sql_type())!
		return storage.ColumnValue(fixed.fixed_point_text())
	}
	if column.sql_temporal_kind != .none {
		return storage.ColumnValue(value.temporal_text()!)
	}
	typ := column.typ
	return match typ {
		.bool_ { storage.ColumnValue(value.bool_value() == .is_true) }
		.i64_ { storage.ColumnValue(value.int_value()) }
		.f32_, .f64_ {
			normalized := storage.TypedValueEncoder.normalize_float(value.f64_value(), typ) or {
				return error_with_code(err.msg(), vsql.sqlstate_to_int('22003'))
			}
			storage.ColumnValue(normalized)
		}
		.blob_ {
			if source := value.blob_source {
				storage.ColumnValue(storage.decode_blob_ref(hex.decode(source.ref)!)!)
			} else {
				storage.ColumnValue(backend.db.blob_store().put_pinned(value.blob_bytes()!, mut backend.blob_pins)!)
			}
		}
		.bytes_ { storage.ColumnValue(hex.decode(value.string_value())!) }
		.markdown_ { storage.ColumnValue(backend.db.ingest_markdown(value.string_value())!) }
		else { storage.ColumnValue(value.string_value()) }
	}
}

fn (mut backend PollyBackend) apply(table vsql.Table, changes []vsql.RowChange, return_rows bool) ![]vsql.BackendRow {
	if changes.len == 0 {
		return []vsql.BackendRow{}
	}
	spec := backend.spec(table)!
	name := spec.name()
	mut mutate_keys := [][]u8{}
	for change in changes {
		if change.kind in [.update, .delete] && change.row.key.len > 0 {
			mutate_keys << change.row.key
		}
	}
	if mutate_keys.len > 0 {
		lock_outcome := backend.acquire_row_locks(name, mutate_keys, vsql.RowLockClause{
			mode: .update
			wait: .wait
		})!
		if lock_outcome == .snapshot_stale {
			return error_with_code('could not serialize access due to concurrent update',
				vsql.sqlstate_to_int('40001'))
		}
	}
	mut write_set := storage.TypedWriteSet.new()
	mut keys := SqlWriteKeys{}
	mut addresses_unchanged := true
	mut direct := false
	mut view := storage.TableView{}
	if spec.table.primary_key.len > 0 && changes.all(it.kind == .insert) {
		view, direct = backend.primary_lookup(spec)!
	}
	mut returned := []vsql.BackendRow{}
	for change in changes {
		old_key := change.row.key
		row_xmax := if change.kind in [.update, .keep] { i64(1) } else { i64(0) }
		if change.kind in [.delete, .keep] {
			if return_rows {
				returned << vsql.BackendRow{ ...change.row, system_xmax: row_xmax }
			}
			if change.kind == .delete {
				write_set.delete(name, old_key)
				keys.remove(old_key.bytestr())
			}
			continue
		}
		old := if change.kind == .update {
			?storage.TypedRowData(backend.tx.get_row(name, old_key)!.data)
		} else {
			?storage.TypedRowData(none)
		}
		row, changed := backend.convert_write_row(table, spec, change.row.values, old, '')!
		if change.kind == .update && !changed.any(it in spec.table.primary_key) {
			write_set.put_with_changed_columns(name, old_key, row, changed)
			if return_rows {
				returned << vsql.BackendRow{ key: old_key, system_xmax: row_xmax }
			}
			continue
		}
		addresses_unchanged = false
		if spec.table.primary_key.len == 0 {
			key := rand.bytes(16)!
			write_set.put(name, key, row)
			if return_rows {
				returned << vsql.BackendRow{ key: key, system_xmax: row_xmax }
			}
			continue
		}
		if !direct && !keys.loaded {
			keys.load(backend.tx, spec)!
		}
		logical := primary_key(spec.table, row)!
		if direct {
			if logical.bytestr() in keys.reserved_keys || view.contains_key(logical)! {
				return duplicate_sql_primary_key(name)
			}
			keys.reserved_keys[logical.bytestr()] = true
			write_set.put(name, logical, row)
			if return_rows { returned << vsql.BackendRow{ key: logical, system_xmax: row_xmax } }
			continue
		}
		if change.kind == .update {
			keys.remove(old_key.bytestr())
		}
		if keys.owners[logical.bytestr()].len > 0 {
			return duplicate_sql_primary_key(name)
		}
		key := if change.kind == .update && logical == old_key {
			old_key
		} else {
			keys.available(logical)
		}
		keys.add(logical.bytestr(), key.bytestr())
		if change.kind == .update && key == old_key {
			write_set.put_with_changed_columns(name, key, row, changed)
		} else if change.kind == .update {
			write_set.move_sql_row(name, old_key, key, row)
		} else {
			write_set.put(name, key, row)
		}
		if return_rows {
			returned << vsql.BackendRow{ key: key, system_xmax: row_xmax }
		}
	}
	if write_set.len() > 0 {
		// Key moves and mixed insert batches can allocate alternate addresses.
		preserve := direct || (addresses_unchanged && backend.can_preserve_primary(spec))
		backend.tx.apply_write_set(write_set, storage.ChunkConfig.default())!
		if preserve {
			backend.primary_proof = PrimaryLookup{backend.tx.transaction().current_tree().root.cid, spec.table}
		}
	}
	for mut item in returned {
		if item.values.len == 0 {
			xmax := item.system_xmax
			loaded := backend.backend_row(table, spec, backend.tx.get_row(name, item.key)!)!
			item = vsql.BackendRow{ ...loaded, system_xmax: xmax }
		}
	}
	return returned
}

// A timestamp is supplied when an upsert needs to inspect the defaults on a
// proposed insert before deciding whether to use it.
fn (mut backend PollyBackend) convert_write_row(table vsql.Table, spec storage.TypedTableSpec, values map[string]vsql.Value, old ?storage.TypedRowData, timestamp string) !(storage.TypedRowData, []string) {
	mut row := storage.TypedRowData.new()
	mut changed := []string{}
	for index, col in spec.table.columns {
		value := values[table.columns[index].name.sub_entity_name] or {
			if col.default_current_timestamp || col.auto_update_current_timestamp {
				if timestamp != '' {
					row.set(col.name, timestamp)
				}
				continue
			}
			if !col.nullable {
				return error_with_code('23502: column ${col.name} requires a value', vsql.sqlstate_to_int('23502'))
			}
			row.set_null(col.name)
			continue
		}
		if existing_row := old {
			existing := existing_row.get(col.name)!
			converted := backend.sql_value(existing, col)!
			equal := if existing is f64 && !value.is_null {
				existing == value.f64_value()
			} else if existing is storage.BlobRef && !value.is_null {
				sql_blob_sha256([converted])!.string_value() == sql_blob_sha256([value])!.string_value()
			} else {
				converted.is_null == value.is_null && converted.str() == value.str()
			}
			if equal {
				row.set(col.name, existing)
				continue
			}
			changed << col.name
		}
		row.set(col.name, backend.storage_value(value, col)!)
	}
	return row, changed
}

struct SqlWriteKeys {
mut:
	loaded           bool
	owners           map[string][]string
	logical_keys     map[string]string
	reserved_keys    map[string]bool
	pending_removals map[string]bool
}

fn (mut keys SqlWriteKeys) load(tx storage.TransactionSession, spec storage.TypedTableSpec) ! {
	mut cursor := tx.table_cursor(spec.name(), []u8{}, 0)!
	cursor.project(spec.table.primary_key)!
	for {
		stored, found := cursor.next_row()!
		if !found {
			break
		}
		physical := stored.primary_key.bytestr()
		keys.reserved_keys[physical] = true
		if physical !in keys.pending_removals {
			logical := primary_key(spec.table, stored.data)!.bytestr()
			keys.add(logical, physical)
		}
	}
	keys.pending_removals.clear()
	keys.loaded = true
}

fn (mut keys SqlWriteKeys) add(logical string, physical string) {
	keys.owners[logical] << physical
	keys.logical_keys[physical] = logical
	keys.reserved_keys[physical] = true
}

fn (mut keys SqlWriteKeys) remove(physical string) {
	if !keys.loaded {
		keys.pending_removals[physical] = true
		return
	}
	logical := keys.logical_keys[physical] or { return }
	keys.owners[logical] = keys.owners[logical].filter(it != physical)
	keys.logical_keys.delete(physical)
}

fn (keys SqlWriteKeys) available(canonical []u8) []u8 {
	if canonical.bytestr() !in keys.reserved_keys {
		return canonical
	}
	// Keep native keys and keys already used by this statement reserved.
	// The write batch uses a separate physical key for each row.
	prefix := '\x00sql:${canonical.hex()}:'
	for suffix := 1; ; suffix++ {
		key := prefix + suffix.str()
		if key !in keys.reserved_keys {
			return key.bytes()
		}
	}
	return []u8{}
}

fn duplicate_sql_primary_key(table_name string) IError {
	return error_with_code('23505: duplicate primary key in ${table_name}', vsql.sqlstate_to_int('23505'))
}

fn primary_key(table storage.TableDef, row storage.TypedRowData) ![]u8 {
	mut parts := []string{}
	for column in table.primary_key_columns()! {
		value := row.get(column.name)!
		if value is storage.NullValue {
			return error('23502: primary key column ${column.name} is NULL')
		}
		if table.primary_key.len == 1 {
			match value {
				string { return value.bytes() }
				i64 { return value.str().bytes() }
				bool { return value.str().bytes() }
				[]u8 { return value.clone() }
				else {}
			}
		}
		parts << hex.encode(storage.TypedValueEncoder.encode_value(value, column.typ)!)
	}
	return parts.join('/').bytes()
}


fn (mut backend PollyBackend) create_table(table vsql.Table) ! {
	names := backend.tx.table_names()
	mut native_name := table.name.entity_name
	if native_name == storage.s3_endpoint_table_name && table.name.schema_name == vsql.default_schema_name {
		return error('reserved table name: ${native_name}')
	}
	if table.name.schema_name != vsql.default_schema_name {
		native_name = vsql.Identifier{
			schema_name: table.name.schema_name
			entity_name: table.name.entity_name
		}.str()
	}
	base_name := native_name
	for suffix := 2; native_name in names; suffix++ {
		native_name = '${base_name}#${suffix}'
	}
	mut columns := []storage.ColumnDef{cap: table.columns.len}
	for col in table.columns {
		column := native_column_definition(col, col.name.sub_entity_name in table.primary_key)!
		default_value := table.column_defaults[col.name.sub_entity_name] or { vsql.ColumnDefault{} }
		columns << backend.native_column_default(column, default_value)!
	}
	def := storage.TableDef.new_sql(native_name, columns, table.primary_key)!
	backend.tx.stage_sql_table(storage.TypedTableSpec.new(def, [])!, table.name.schema_name,
		table.name.entity_name)!
	if table.constraints.len > 0 {
		backend.stage_constraints(native_name, table.name, table.constraints)!
	}
}

fn native_column_definition(col vsql.Column, primary bool) !storage.ColumnDef {
	temporal_kind := temporal_storage_kind(col.typ.typ)
	fixed_kind := fixed_storage_kind(col.typ.typ)
	typ := match col.typ.typ {
		.is_blob { storage.ColumnType.blob_ }
		.is_jsonb { storage.ColumnType.json_ }
		.is_boolean { storage.ColumnType.bool_ }
		.is_bigint, .is_integer, .is_smallint { storage.ColumnType.i64_ }
		.is_real { storage.ColumnType.f32_ }
		.is_double_precision { storage.ColumnType.f64_ }
		.is_character, .is_varchar, .is_text_array, .is_date, .is_time_without_time_zone,
		.is_time_with_time_zone,
		.is_timestamp_without_time_zone, .is_timestamp_with_time_zone, .is_decimal,
		.is_numeric {
			storage.ColumnType.string_
		}
		else { return error('PollyDB has no SQL column mapping for ${col.typ}') }
	}
	name := col.name.sub_entity_name
	integer_bits := match col.typ.typ {
		.is_smallint { u8(16) }
		.is_integer { u8(32) }
		else { u8(0) }
	}
	is_character := col.typ.typ in [.is_character, .is_varchar]
	characters := if is_character { col.typ.size } else { 0 }
	if col.typ.typ == .is_character && characters <= 0 {
		return error('a character column requires a positive length: ${name}')
	}
	base := storage.ColumnDef.new(name, typ, !col.not_null && !primary)!
	width_column := base.with_widths(integer_bits, characters, col.typ.typ == .is_character)!
	temporal_column := width_column.with_sql_temporal(temporal_kind,
		if temporal_kind == .none { 0 } else { col.typ.size })!
	return temporal_column.with_sql_fixed_point(fixed_kind,
		if fixed_kind == .none { 0 } else { col.typ.size },
		if fixed_kind == .none { 0 } else { int(col.typ.scale) })
}

fn (mut backend PollyBackend) drop_table(table vsql.Table) ! {
	spec := backend.spec(table)!
	backend.tx.stage_drop_table(backend.db, spec.name()) or {
		if err.code() == vsql.sqlstate_to_int('2BP01') {
			return err
		}
		return error_with_code('2BP01: ${err.msg()}', vsql.sqlstate_to_int('2BP01'))
	}
}

fn (mut backend PollyBackend) mark_pg_table_load(table vsql.Table) ! {
	backend.tx.mark_sql_table_load(backend.spec(table)!.name())
}
