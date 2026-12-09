module pollysql

import storage
import vsql

pub enum Engine {
	pollytree
	file
	memory
}

pub struct CreateOptions {
pub:
	engine Engine
	branch string = 'main'
}

pub fn parse_engine(name string) !Engine {
	return match name.to_lower() {
		'pollytree' { .pollytree }
		'file' { .file }
		'memory' { .memory }
		else { error('unknown engine "${name}" (expected pollytree, file, or memory)') }
	}
}

// create_database creates a new database and opens the selected engine.
pub fn create_database(root_dir string, options CreateOptions) !&vsql.Connection {
	match options.engine {
		.pollytree {
			status := storage.PersistentDatabase.inspect(root_dir, options.branch)!
			if status.repository_exists || status.catalog_exists {
				return error('database already exists: ${root_dir}')
			}
			mut database := storage.PersistentDatabase.init(root_dir, options.branch)!
			database.close()!
			return open(root_dir, options.branch, options.branch)
		}
		.file {
			mut database := storage.create_file_database(root_dir, options.branch)!
			return open_local(mut database, database.default_branch)
		}
		.memory {
			mut database := storage.MemoryDatabase.new(options.branch)!
			return open_memory(mut database, options.branch)
		}
	}
}

// Open another SQL connection to a live in-process database.
pub fn open_memory(mut database storage.MemoryDatabase, branch string) !&vsql.Connection {
	return open_local(mut database, branch)
}

fn open_local(mut database storage.MemoryDatabase, branch string) !&vsql.Connection {
	_ = database.begin(branch)!
	mut backend := &PollyBackend{
		default_branch: database.default_branch
		branch:         branch
		local:          &database
	}
	return open_sql_backend(mut backend)
}

// open_file_database opens a standalone PollyDB file.
pub fn open_file_database(path string) !&vsql.Connection {
	mut database := storage.open_file_database(path)!
	return open_local(mut database, database.default_branch)
}
