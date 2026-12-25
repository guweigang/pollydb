module storage

import core
import crypto.sha256
import os
import sync
import time

// These files are the inputs to open_published. The metadata and catalog are
// atomically replaced. The journals grow by append and are unlinked at checkpoint.
struct CatalogSourceVersion {
	present bool
	device  u64
	inode   u64
	size    u64
	digest  string
}

struct CatalogSource {
	path    string
	version CatalogSourceVersion
}

@[heap]
struct PublishedCatalog {
	sources []CatalogSource
mut:
	database   PersistentDatabase
	pins       []os.File
	references int
}

@[heap]
struct PublishedCatalogCache {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	current map[string]&PublishedCatalog
	order   []string
}

const published_catalog_capacity = 32
const published_catalog_cache = &PublishedCatalogCache{}

pub fn published_catalog_cache_len() int {
	mut cache := published_catalog_cache
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	return cache.current.len
}

fn invalidate_published_catalog(root_dir string) {
	prefix := root_dir + '\x00'
	mut cache := published_catalog_cache
	mut evicted := []&PublishedCatalog{}
	mut mutex := cache.mutex
	mutex.@lock()
	mut kept := []string{cap: cache.order.len}
	for key in cache.order {
		if key.starts_with(prefix) {
			if snapshot := cache.current[key] {
				evicted << snapshot
			}
			cache.current.delete(key)
		} else {
			kept << key
		}
	}
	cache.order = kept
	mutex.unlock()
	for snapshot in evicted {
		release_published_catalog(snapshot)
	}
}

fn catalog_source_version(path string) !CatalogSourceVersion {
	info := os.stat(path) or {
		if os.is_not_exist(err) {
			return CatalogSourceVersion{}
		}
		return err
	}
	$if windows {
		// The portable Windows Stat does not expose a reliable file identity.
		return CatalogSourceVersion{ present: true, digest: sha256.sum(os.read_bytes(path)!).hex() }
	} $else {
		return CatalogSourceVersion{ present: true, device: info.dev, inode: info.inode, size: info.size }
	}
}

fn (snapshot &PublishedCatalog) matches_publication() bool {
	for source in snapshot.sources {
		current := catalog_source_version(source.path) or { return false }
		if current != source.version {
			return false
		}
	}
	return true
}

fn retain_current_catalog(key string) ?&PublishedCatalog {
	mut cache := published_catalog_cache
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	mut snapshot := cache.current[key] or { return none }
	snapshot.references++
	return snapshot
}

fn release_published_catalog(snapshot &PublishedCatalog) {
	mut retained := snapshot
	mut mutex := published_catalog_cache.mutex
	mutex.@lock()
	retained.references--
	last := retained.references == 0
	mutex.unlock()
	if last {
		retained.database.close_without_checkpoint()
		for mut file in retained.pins {
			file.close()
		}
	}
}

fn valid_published_catalog(key string) ?&PublishedCatalog {
	snapshot := retain_current_catalog(key) or { return none }
	if snapshot.matches_publication() {
		return snapshot
	}
	release_published_catalog(snapshot)
	return none
}

fn cache_published_catalog(key string, snapshot &PublishedCatalog) {
	mut cache := published_catalog_cache
	mut removed := ?&PublishedCatalog(none)
	mut mutex := cache.mutex
	mutex.@lock()
	if previous := cache.current[key] {
		removed = previous
	} else {
		if cache.order.len == published_catalog_capacity {
			oldest := cache.order[0]
			removed = cache.current[oldest] or { none }
			cache.current.delete(oldest)
			cache.order.delete(0)
		}
		cache.order << key
	}
	cache.current[key] = snapshot
	mutex.unlock()
	if previous := removed {
		release_published_catalog(previous)
	}
}

fn acquire_published_catalog(root_dir string, default_branch string) !&PublishedCatalog {
	key := root_dir + '\x00' + default_branch
	if snapshot := valid_published_catalog(key) {
		return snapshot
	}
	mut guard := acquire_repository_io(root_dir)!
	defer { guard.release() }
	// Another opener may have published the same revision while we waited.
	if snapshot := valid_published_catalog(key) {
		return snapshot
	}
	mut sources := []CatalogSource{cap: 4}
	mut pins := []os.File{cap: 4}
	mut pinned := false
	defer {
		if !pinned {
			for mut file in pins {
				file.close()
			}
		}
	}
	for path in [repository_metadata_path(root_dir), database_catalog_path(root_dir),
		repository_branch_head_journal_path(root_dir), repository_checkpoint_journal_path(root_dir)] {
		version := catalog_source_version(path)!
		sources << CatalogSource{path, version}
		$if !windows {
			if version.present {
				// Keep unlinked inodes alive so a replacement cannot reuse an ID
				// still held by a published view.
				pins << os.open(path)!
			}
		}
	}
	mut sw := time.new_stopwatch()
	provider := LocalDatabaseBackendProvider.new(root_dir, default_branch)
	mut database := (open_database_profiled_locked(provider, .published, mut sw)!).database
	database.engine.repository.node_store.chunks.published_read_lock = sync.new_mutex()
	database.engine.repository.commit_store.chunks.published_read_lock = sync.new_mutex()
	snapshot := &PublishedCatalog{ sources: sources, database: database, pins: pins, references: 2 }
	pinned = true
	cache_published_catalog(key, snapshot)
	return snapshot
}

// Open a reader for a canonical local repository path. The reader must be
// closed when its transaction ends. Catalog state and the chunk indexes belong
// to the published revision, and each reader keeps its own session state.
pub fn PersistentDatabase.open_catalog_snapshot(root_dir string, default_branch string) !PersistentDatabase {
	snapshot := acquire_published_catalog(root_dir, default_branch)!
	return PersistentDatabase{
		...snapshot.database
		published_catalog:  snapshot
		index_counts:       core.FifoCache[int]{capacity: snapshot.database.index_counts.capacity}
		markdown_sources:   map[string]string{}
		markdown_fts_texts: map[string]string{}
	}
}
