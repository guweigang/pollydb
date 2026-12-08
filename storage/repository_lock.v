module storage

import os
import os.filelock
import sync

// POSIX file locks are process-scoped. The mutex also serializes publishers
// using separate handles inside the same process.
const repository_io_mutex = sync.new_mutex()

fn acquire_repository_io(root_dir string) !filelock.FileLock {
	mut mutex := repository_io_mutex
	mutex.@lock()
	return lock_repository_file(root_dir) or {
		mutex.unlock()
		return err
	}
}

fn lock_repository_file(root_dir string) !filelock.FileLock {
	path := os.join_path(repository_layout_dir(root_dir), 'repository.lock')
	os.mkdir_all(os.dir(path))!
	mut file := os.open_append(path)!
	file.close()
	mut guard := filelock.new_file(path, filelock.LockOptions{ mode: .exclusive })
	guard.acquire()!
	return guard
}

fn release_repository_io(mut guard filelock.FileLock) {
	guard.release()
	mut mutex := repository_io_mutex
	mutex.unlock()
}
