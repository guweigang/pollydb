module storage

import os
import os.filelock
import sync

@[heap]
struct RepositoryLockEntry {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	users int
}

@[heap]
struct RepositoryLocks {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	entries map[string]&RepositoryLockEntry
}

const repository_locks = &RepositoryLocks{}

// RepositoryIoGuard keeps the process-local mutex and interprocess file lock
// together. POSIX record locks alone cannot serialize threads in one process.
pub struct RepositoryIoGuard {
	path  string
	entry &RepositoryLockEntry
mut:
	file filelock.FileLock
}

fn (mut locks RepositoryLocks) retain(path string) &RepositoryLockEntry {
	mut mutex := locks.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	mut entry := locks.entries[path] or {
		new_entry := &RepositoryLockEntry{}
		locks.entries[path] = new_entry
		new_entry
	}
	entry.users++
	return entry
}

fn (mut locks RepositoryLocks) forget(path string, mut entry RepositoryLockEntry) {
	mut mutex := locks.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	entry.users--
	if entry.users == 0 {
		locks.entries.delete(path)
	}
}

fn repository_lock_path(root_dir string, name string) !string {
	directory := repository_layout_dir(root_dir)
	mkdir_storage_path(directory)!
	$if windows {
		// Resolve the directory only. On Windows real_path opens its target
		// with FILE_SHARE_READ. Opening the lock itself before retain() can
		// deny another worker's write access even while it holds the mutex.
		canonical := os.real_path(directory)
		if directory.starts_with(r'\\?\') {
			return os.join_path(extended_storage_path(canonical)!, name)
		}
		return os.join_path(canonical, name)
	} $else {
		return os.real_path(os.join_path(os.real_path(directory), name))
	}
}

fn acquire_repository_io(root_dir string) !RepositoryIoGuard {
	return acquire_repository_lock(repository_lock_path(root_dir, 'repository.lock')!)
}

// acquire_repository_sql_io serializes the SQL operations that need both a
// stable repository and SQL sidecars. It uses the existing sql.lock file.
pub fn acquire_repository_sql_io(root_dir string) !RepositoryIoGuard {
	return acquire_repository_lock(repository_lock_path(root_dir, 'sql.lock')!)
}

fn acquire_repository_lock(path string) !RepositoryIoGuard {
	mut locks := repository_locks
	mut entry := locks.retain(path)
	mut mutex := entry.mutex
	mutex.@lock()
	guard := lock_repository_file(path) or {
		mutex.unlock()
		locks.forget(path, mut entry)
		return err
	}
	return RepositoryIoGuard{ path: path, entry: entry, file: guard }
}

fn lock_repository_file(path string) !filelock.FileLock {
	// Opening and closing this descriptor must happen under the path mutex:
	// POSIX can drop a process's record lock when any descriptor is closed.
	mut file := os.open_append(path)!
	file.close()
	mut guard := filelock.new_file(path, filelock.LockOptions{ mode: .exclusive })
	guard.acquire()!
	return guard
}

pub fn (mut guard RepositoryIoGuard) release() {
	guard.file.release()
	mut mutex := guard.entry.mutex
	mutex.unlock()
	mut locks := repository_locks
	mut entry := guard.entry
	locks.forget(guard.path, mut entry)
}

fn release_repository_io(mut guard RepositoryIoGuard) {
	guard.release()
}
