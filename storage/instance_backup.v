module storage

import os

// with_backup_sources blocks cooperating repository publishers and SQLite writers
// until the caller has copied every source. The daemon separately gates PG and HTTP.
pub fn with_backup_sources(repositories []string, files []string, capture fn () !) ! {
	// Order the canonical paths before acquiring any lock. Overlapping
	// backups can list the same repositories in different orders or by aliases.
	mut paths := map[string]bool{}
	for root in repositories {
		paths[repository_lock_path(root, 'repository.lock')!] = true
	}
	mut guards := []RepositoryIoGuard{cap: paths.len}
	defer {
		for i := guards.len - 1; i >= 0; i-- {
			guards[i].release()
		}
	}
	for path in paths.keys().sorted() {
		guards << acquire_repository_lock(path)!
	}
	mut connections := []SqliteDatabase{}
	defer {
		for mut connection in connections {
			connection.close() or {}
		}
	}
	for path in files {
		mut connection := open_sqlite_database(path, false)!
		connections << connection
		connection.exec_none('BEGIN IMMEDIATE')!
	}
	capture()!
}

// save_memory_backup writes each branch in the native SQLite storage format.
// All branches share the captured catalog and sequence counters.
pub fn (mut database MemoryDatabase) save_memory_backup(directory string) ! {
	mut mutex := database.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if database.file_path != '' {
		return error('expected a memory database')
	}
	os.mkdir_all(directory)!
	names := database.branches.keys().sorted()
	for index, name in names {
		branch := database.branches[name]
		path := os.join_path(directory, '${index}.pollydb')
		image := MemoryDatabase{ ...database, default_branch: name }
		image.initialize_file(path)!
		image.write_memory_branch(path, branch)!
	}
	os.write_file(os.join_path(directory, 'default'), database.default_branch)!
}

fn (database &MemoryDatabase) write_memory_branch(path string, branch MemoryBranch) ! {
	mut db := open_sqlite_database(path, false)!
	defer { db.close() or {} }
	db.exec_none('BEGIN IMMEDIATE')!
	db.publish_file_tree(Tree{}, branch.tree)!
	state := db.prepare('UPDATE file_state SET generation = ?, catalog_generation = ?, root = ?')!
	defer { C.sqlite3_finalize(state) }
	db.bind_i64(state, 1, i64(branch.generation))!
	db.bind_i64(state, 2, i64(database.catalog_generation))!
	db.bind_text(state, 3, branch.tree.root.cid)!
	db.step_done(state)!
	counter := db.prepare('INSERT INTO file_counters VALUES (?, ?)')!
	defer { C.sqlite3_finalize(counter) }
	for id, value in database.counters {
		db.bind_text(counter, 1, id)!
		db.bind_blob(counter, 2, value)!
		db.step_done(counter)!
		sqlite_stmt_reset(counter)
	}
	db.exec_none('COMMIT')!
}

// open_memory_backup loads an image into RAM and detaches it from the source files.
pub fn open_memory_backup(directory string) !&MemoryDatabase {
	default_branch := os.read_file(os.join_path(directory, 'default'))!
	mut branches := map[string]MemoryBranch{}
	mut primary := ?&MemoryDatabase(none)
	for file in os.ls(directory)!.sorted() {
		if !file.ends_with('.pollydb') {
			continue
		}
		mut image := open_file_database(os.join_path(directory, file))!
		image.refresh_file()!
		if image.default_branch in branches {
			return error('duplicate branch in memory backup')
		}
		branches[image.default_branch] = image.branches[image.default_branch]
		if image.default_branch == default_branch {
			mut db := image.open_file_connection()!
			defer { db.close() or {} }
			image.counters = db.file_counters()!
			primary = image
		}
	}
	mut result := primary or { return error('default branch is absent from memory backup') }
	result.file_path = ''
	result.branches = branches.move()
	return result
}

// copy_backup_file uses SQLite to take the copy under the reserved write lock
// held by with_backup_sources, without opening or closing a raw SQLite descriptor.
pub fn copy_backup_file(source string, destination string) ! {
	mut db := open_sqlite_database(source, false)!
	defer { db.close() or {} }
	stmt := db.prepare('VACUUM INTO ?')!
	defer { C.sqlite3_finalize(stmt) }
	db.bind_text(stmt, 1, destination)!
	db.step_done(stmt)!
}
