module storage

import os
import rand
import sync

const file_application_id = 0x504f4c59
const file_format_version = 1

// create_file_database publishes a complete standalone database without overwriting an existing path.
pub fn create_file_database(path string, branch string) !&MemoryDatabase {
	if path == '' || path == ':memory:' || os.exists(path) {
		return error('provide a new file path for the file engine: ${path}')
	}
	database := MemoryDatabase.new(branch)!
	location := os.abs_path(path)
	stage := os.join_path(os.dir(location), '.polly-file-${rand.uuid_v4()}')
	os.mkdir(stage, mode: 0o700)!
	defer {
		os.rmdir_all(stage) or {}
	}
	template := os.join_path(stage, 'database.pollydb')
	database.initialize_file(template)!
	os.link(template, location)!
	return open_file_database(location)
}

fn (database &MemoryDatabase) initialize_file(path string) ! {
	mut db := open_sqlite_database(path, true)!
	defer {
		db.close() or {}
	}
	db.exec_none('
		PRAGMA journal_mode = DELETE;
		PRAGMA synchronous = FULL;
		BEGIN IMMEDIATE;
		PRAGMA application_id = ${file_application_id};
		PRAGMA user_version = ${file_format_version};
		CREATE TABLE file_state (
			singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
			database_id TEXT NOT NULL,
			branch TEXT NOT NULL,
			generation INTEGER NOT NULL,
			catalog_generation INTEGER NOT NULL,
			root TEXT NOT NULL,
			catalog BLOB NOT NULL
		);
		CREATE TABLE file_nodes (cid TEXT PRIMARY KEY, payload BLOB NOT NULL) WITHOUT ROWID;
		CREATE TABLE file_counters (id TEXT PRIMARY KEY, value BLOB NOT NULL) WITHOUT ROWID;
	')!
	stmt := db.prepare("INSERT INTO file_state VALUES (1, ?, ?, 0, 0, '', ?)")!
	defer {
		C.sqlite3_finalize(stmt)
	}
	db.bind_text(stmt, 1, database.id)!
	db.bind_text(stmt, 2, database.default_branch)!
	db.bind_blob(stmt, 3, database.file_catalog())!
	db.step_done(stmt)!
	db.exec_none('COMMIT')!
}

// open_file_database opens an existing standalone database without creating or rewriting it.
pub fn open_file_database(path string) !&MemoryDatabase {
	if !os.is_file(path) {
		return error('file database does not exist: ${path}')
	}
	location := os.real_path(path)
	mut db := open_sqlite_database(location, false)!
	defer {
		db.close() or {}
	}
	id := db.q_int('PRAGMA application_id') or { 0 }
	if id != file_application_id {
		return error('expected a PollyDB .pollydb file: ${path}')
	}
	version := db.q_int('PRAGMA user_version')!
	if version != file_format_version {
		return error('unsupported .pollydb format version: ${version}')
	}
	stmt := db.prepare('SELECT database_id, branch FROM file_state WHERE singleton = 1')!
	defer {
		C.sqlite3_finalize(stmt)
	}
	if !db.file_step_row(stmt)! {
		return error('missing .pollydb database state')
	}
	return &MemoryDatabase{
		id:             sqlite_stmt_text(stmt, 0)
		default_branch: sqlite_stmt_text(stmt, 1)
		mutex:          sync.new_mutex()
		file_path:      location
	}
}

// is_file_backed reports whether this store publishes its nodes to a .pollydb file.
pub fn (database &MemoryDatabase) is_file_backed() bool {
	return database.file_path != ''
}

fn (database &MemoryDatabase) open_file_connection() !SqliteDatabase {
	return open_sqlite_database(database.file_path, false)
}

fn (mut database MemoryDatabase) refresh_file() ! {
	mut db := database.open_file_connection()!
	defer {
		db.close() or {}
	}
	db.exec_none('BEGIN')!
	database.load_file_snapshot(&db)!
	db.exec_none('COMMIT')!
}

fn (mut database MemoryDatabase) load_file_snapshot(db &SqliteDatabase) ! {
	stmt := db.prepare('SELECT database_id, branch, generation, catalog_generation, root, catalog FROM file_state WHERE singleton = 1')!
	defer {
		C.sqlite3_finalize(stmt)
	}
	if !db.file_step_row(stmt)! || sqlite_stmt_text(stmt, 0) != database.id
		|| sqlite_stmt_text(stmt, 1) != database.default_branch {
		return error('.pollydb database changed on disk: ${database.file_path}')
	}
	root := sqlite_stmt_text(stmt, 4)
	current := database.branches[database.default_branch].tree
	tree := if root == current.root.cid { current } else { db.load_file_tree(root)! }
	catalog, _, _, metadata := catalog_from_data(sqlite_stmt_blob(stmt, 5))!
	database.branches[database.default_branch] = MemoryBranch{
		generation: u64(C.sqlite3_column_int64(stmt, 2))
		tree:       tree
	}
	database.catalog_generation = u64(C.sqlite3_column_int64(stmt, 3))
	database.specs = catalog.values()
	database.schemas = metadata.sql_schemas
	database.sequences = metadata.sql_sequences
	database.views = metadata.sql_views
	database.constraints = metadata.sql_table_constraints
}

fn (db &SqliteDatabase) load_file_tree(root string) !Tree {
	if root == '' {
		return Tree{}
	}
	stmt := db.prepare('SELECT cid, payload FROM file_nodes')!
	defer {
		C.sqlite3_finalize(stmt)
	}
	mut store := MemoryNodeStore.new()
	for db.file_step_row(stmt)! {
		cid := sqlite_stmt_text(stmt, 0)
		store.put(Node.from_data_with_cid(sqlite_stmt_blob(stmt, 1), cid)!)!
	}
	return Tree.load(root, mut store)
}

fn (database &MemoryDatabase) file_catalog() []u8 {
	mut catalog := map[string]TypedTableSpec{}
	for spec in database.specs {
		catalog[spec.table.name] = spec
	}
	return catalog_data(catalog, map[string]AggregateProjectionDef{}, map[string]MemoryCapabilityDef{},
		CatalogMetadata{
			sql_schemas:           database.schemas
			sql_sequences:         database.sequences
			sql_views:             database.views
			sql_table_constraints: database.constraints
		})
}

fn (mut database MemoryDatabase) commit_file(session TransactionSession) ! {
	mut db := database.open_file_connection()!
	defer {
		db.close() or {}
	}
	db.exec_none('PRAGMA synchronous = FULL; BEGIN IMMEDIATE')!
	database.load_file_snapshot(&db)!
	previous := database.branches[database.default_branch]
	database.counters = db.file_counters()!
	previous_counters := database.counters.keys()
	database.commit_session(session)!
	if session.has_changes() {
		current := database.branches[database.default_branch]
		db.publish_file_tree(previous.tree, current.tree)!
		for id in previous_counters {
			if id !in database.counters {
				db.remove_file_entry('DELETE FROM file_counters WHERE id = ?', id)!
			}
		}
		stmt := db.prepare('UPDATE file_state SET generation = ?, catalog_generation = ?, root = ?, catalog = ? WHERE singleton = 1')!
		defer {
			C.sqlite3_finalize(stmt)
		}
		db.bind_i64(stmt, 1, i64(current.generation))!
		db.bind_i64(stmt, 2, i64(database.catalog_generation))!
		db.bind_text(stmt, 3, current.tree.root.cid)!
		db.bind_blob(stmt, 4, database.file_catalog())!
		db.step_done(stmt)!
	}
	db.exec_none('COMMIT')!
}

fn (db &SqliteDatabase) publish_file_tree(previous Tree, current Tree) ! {
	if previous.root.cid == current.root.cid {
		return
	}
	delta := previous.delta(current)
	stmt := db.prepare('INSERT INTO file_nodes VALUES (?, ?)')!
	defer {
		C.sqlite3_finalize(stmt)
	}
	for cid in delta.added_cids {
		node := current.nodes.get(cid) or { return error('missing .pollydb tree node: ${cid}') }
		db.bind_text(stmt, 1, cid)!
		db.bind_blob(stmt, 2, node.data)!
		db.step_done(stmt)!
		sqlite_stmt_reset(stmt)
	}
	for cid in delta.removed_cids {
		db.remove_file_entry('DELETE FROM file_nodes WHERE cid = ?', cid)!
	}
}

fn (db &SqliteDatabase) remove_file_entry(query string, key string) ! {
	stmt := db.prepare(query)!
	defer {
		C.sqlite3_finalize(stmt)
	}
	db.bind_text(stmt, 1, key)!
	db.step_done(stmt)!
}

fn (db &SqliteDatabase) file_counters() !map[string][]u8 {
	stmt := db.prepare('SELECT id, value FROM file_counters')!
	defer {
		C.sqlite3_finalize(stmt)
	}
	mut counters := map[string][]u8{}
	for db.file_step_row(stmt)! {
		counters[sqlite_stmt_text(stmt, 0)] = sqlite_stmt_blob(stmt, 1)
	}
	return counters
}

fn (db &SqliteDatabase) file_counter(id string) ![]u8 {
	stmt := db.prepare('SELECT value FROM file_counters WHERE id = ?')!
	defer {
		C.sqlite3_finalize(stmt)
	}
	db.bind_text(stmt, 1, id)!
	return if db.file_step_row(stmt)! { sqlite_stmt_blob(stmt, 0) } else { []u8{} }
}

fn (mut database MemoryDatabase) advance_file_sequence(sequence SQLSequence) !i64 {
	mut db := database.open_file_connection()!
	defer {
		db.close() or {}
	}
	db.exec_none('PRAGMA synchronous = FULL; BEGIN IMMEDIATE')!
	database.load_file_snapshot(&db)!
	database.counters[sequence.storage_id] = db.file_counter(sequence.storage_id)!
	value := database.advance_sequence(sequence)!
	stmt := db.prepare('REPLACE INTO file_counters VALUES (?, ?)')!
	defer {
		C.sqlite3_finalize(stmt)
	}
	db.bind_text(stmt, 1, sequence.storage_id)!
	db.bind_blob(stmt, 2, database.counters[sequence.storage_id])!
	db.step_done(stmt)!
	db.exec_none('COMMIT')!
	return value
}

fn (db &SqliteDatabase) file_step_row(stmt &C.sqlite3_stmt) !bool {
	return match C.sqlite3_step(stmt) {
		sqlite_row_code { true }
		sqlite_done_code { false }
		else { error(unsafe { cstring_to_vstring(C.sqlite3_errmsg(db.conn)).clone() }) }
	}
}

fn (db &SqliteDatabase) bind_blob(stmt &C.sqlite3_stmt, idx int, value []u8) ! {
	// SQLITE_TRANSIENT gives SQLite its own copy, including for temporary catalog encodings.
	if C.sqlite3_bind_blob(stmt, idx, value.data, value.len, unsafe { voidptr(-1) }) != sqlite_ok_code {
		return error(unsafe { cstring_to_vstring(C.sqlite3_errmsg(db.conn)).clone() })
	}
}

fn sqlite_stmt_blob(stmt &C.sqlite3_stmt, idx int) []u8 {
	value := C.sqlite3_column_blob(stmt, idx)
	if value == unsafe { nil } {
		return []u8{}
	}
	return unsafe { value.vbytes(C.sqlite3_column_bytes(stmt, idx)).clone() }
}
