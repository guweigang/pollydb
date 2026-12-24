module storage

import rand
import sync

struct MemoryBranch {
	tree       Tree
	generation u64
}

// MemoryDatabase keeps the same typed catalog and transactional row storage as
// PollyDB's persistent engine. The file engine uses the same transaction
// sessions and publishes a single branch and its catalog to disk.
@[heap]
pub struct MemoryDatabase {
	id    string
	mutex &sync.Mutex
pub:
	default_branch string
mut:
	file_path          string
	branches           map[string]MemoryBranch
	specs              []TypedTableSpec
	catalog_generation u64
	schemas            map[string]bool
	sequences          map[string]SQLSequence
	counters           map[string][]u8
	views              map[string]SQLView
	constraints        map[string][]SQLConstraint
}

pub fn (db &MemoryDatabase) lock_scope_id() string {
	return if db.file_path != '' { 'file:' + db.file_path } else { 'mem:' + db.id }
}

pub fn MemoryDatabase.new(default_branch string) !&MemoryDatabase {
	if default_branch == '' {
		return error('memory database requires a default branch')
	}
	return &MemoryDatabase{
		id:             rand.uuid_v4()
		mutex:          sync.new_mutex()
		default_branch: default_branch
		branches:       {
			default_branch: MemoryBranch{}
		}
	}
}

pub fn (mut database MemoryDatabase) create_branch(name string, from string) ! {
	mut mutex := database.mutex
	mutex.@lock()
	defer {
		mutex.unlock()
	}
	if database.file_path != '' {
		return error('branches require the pollytree or memory engine')
	}
	if name == '' || name in database.branches {
		return error('invalid or duplicate memory branch: ${name}')
	}
	branch := database.branches[from] or { return error('memory branch does not exist: ${from}') }
	database.branches[name] = MemoryBranch{ tree: branch.tree }
}

pub fn (mut database MemoryDatabase) begin(branch string) !TransactionSession {
	mut mutex := database.mutex
	mutex.@lock()
	defer {
		mutex.unlock()
	}
	if database.file_path != '' {
		database.refresh_file()!
	}
	return database.begin_snapshot(branch)
}

fn (mut database MemoryDatabase) begin_snapshot(branch string) !TransactionSession {
	snapshot := database.branches[branch] or { return error('memory branch does not exist: ${branch}') }
	return TransactionSession{
		root_dir:              database.id
		branch_name:           branch
		specs:                 database.specs.clone()
		working_set:           TypedWorkingSet.new(branch, snapshot.generation.str(), snapshot.tree, database.specs)!
		catalog_revision:      database.catalog_generation.str().bytes()
		sql_schemas:           database.schemas.clone()
		sql_sequences:         database.sequences.clone()
		sql_views:             database.views.clone()
		sql_table_constraints: database.constraints.clone()
		memory_database:       &database
	}
}

pub fn (mut database MemoryDatabase) commit(session TransactionSession) ! {
	mut mutex := database.mutex
	mutex.@lock()
	defer {
		mutex.unlock()
	}
	if database.file_path != '' {
		database.commit_file(session)!
		return
	}
	database.commit_session(session)!
}

fn (mut database MemoryDatabase) commit_session(session TransactionSession) ! {
	if session.root_dir != database.id {
		return error('transaction belongs to a different database')
	}
	branch := database.branches[session.branch_name] or {
		return error('memory branch does not exist: ${session.branch_name}')
	}
	if session.working_set.base_commit_cid != branch.generation.str()
		|| session.catalog_revision.bytestr() != database.catalog_generation.str() {
		if session.sql_table_load != '' {
			mut current := database.begin_snapshot(session.branch_name)!
			session.replay_sql_table_load(mut current)!
			return database.commit_session(current)
		}
		return sql_constraint_error('40001', 'database changed during the transaction')
	}
	for id, expected in session.sequence_counter_checks {
		if database.counters[id] != expected {
			return sql_constraint_error('40001', 'SQL sequence changed during the transaction')
		}
	}
	if !session.has_changes() {
		return
	}
	specs := session.working_set.tx.specs
	tree := session.working_set.tx.current_tree()
	if session.has_catalog_changes() {
		validate_sql_view_catalog(session.sql_views, specs, session.sql_schemas)!
		validate_sql_constraint_catalog(session.sql_table_constraints, specs)!
		for name, snapshot in database.branches {
			current := if name == session.branch_name { tree } else { snapshot.tree }
			for spec in session.working_set.specs {
				if spec.table.sql_layout.slots.len > 0 {
					validate_layout_tree(current, spec.table) or {
						return error_with_code('branch ${name}: ${err.msg()}', err.code())
					}
				}
			}
			validate_sql_constraint_tree(current, specs, session.sql_table_constraints) or {
				return error_with_code('branch ${name}: ${err.msg()}', err.code())
			}
		}
		database.specs = session.working_set.specs.clone()
		database.schemas = session.sql_schemas.clone()
		database.sequences = session.sql_sequences.clone()
		database.views = session.sql_views.clone()
		database.constraints = session.sql_table_constraints.clone()
		database.catalog_generation++
		for id in database.counters.keys() {
			if !database.sequences.values().any(it.storage_id == id) {
				database.counters.delete(id)
			}
		}
	}
	database.branches[session.branch_name] = MemoryBranch{
		tree:       tree
		generation: branch.generation + 1
	}
}

fn (database MemoryDatabase) counter(id string) ![]u8 {
	mut mutex := database.mutex
	mutex.@lock()
	defer {
		mutex.unlock()
	}
	if database.file_path != '' {
		mut db := database.open_file_connection()!
		defer {
			db.close() or {}
		}
		return db.file_counter(id)
	}
	return database.counters[id].clone()
}

fn (mut database MemoryDatabase) next_sequence(sequence SQLSequence) !i64 {
	mut mutex := database.mutex
	mutex.@lock()
	defer {
		mutex.unlock()
	}
	if database.file_path != '' {
		return database.advance_file_sequence(sequence)
	}
	return database.advance_sequence(sequence)
}

fn (mut database MemoryDatabase) advance_sequence(sequence SQLSequence) !i64 {
	actual := database.sequences[sequence_key(sequence.schema, sequence.name)] or { SQLSequence{} }
	if actual.storage_id != sequence.storage_id {
		return sql_constraint_error('40001', 'SQL sequence changed during the transaction')
	}
	value, bytes := advance_sequence_counter(sequence, database.counters[sequence.storage_id])!
	database.counters[sequence.storage_id] = bytes
	return value
}
