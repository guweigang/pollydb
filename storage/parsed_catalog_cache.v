module storage

import core
import crypto.sha256
import os
import sync

@[heap]
struct ParsedCatalog {
	revision            []u8
	catalog             map[string]TypedTableSpec
	projectors          map[string]AggregateProjectionDef
	memory_capabilities map[string]MemoryCapabilityDef
	metadata            CatalogMetadata
}

@[heap]
struct ParsedCatalogCache {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	entries core.FifoCache[&ParsedCatalog] = core.FifoCache[&ParsedCatalog]{
		capacity: 16
	}
}

const parsed_catalog_cache = &ParsedCatalogCache{}

pub fn parsed_catalog_cache_len() int {
	mut cache := parsed_catalog_cache
	mut mutex := cache.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	return cache.entries.len()
}

fn clone_catalog_metadata_shallow(meta CatalogMetadata) CatalogMetadata {
	return CatalogMetadata{
		retired_table_names:   meta.retired_table_names.clone()
		sql_schemas:           meta.sql_schemas.clone()
		sql_sequences:         meta.sql_sequences.clone()
		sql_views:             meta.sql_views.clone()
		sql_table_constraints: meta.sql_table_constraints.clone()
		multipart_receipts:    meta.multipart_receipts.clone()
	}
}

fn cached_catalog_from_data_readonly(data []u8) !&ParsedCatalog {
	if data.len == 0 {
		return &ParsedCatalog{}
	}
	key := sha256.sum(data).hex()
	{
		mut cache := parsed_catalog_cache
		mut mutex := cache.mutex
		mutex.@lock()
		if entry := cache.entries.get(key) {
			if entry.revision == data {
				mutex.unlock()
				return entry
			}
		}
		mutex.unlock()
	}
	catalog, projectors, memory_capabilities, metadata := decode_catalog_from_data(data)!
	entry := &ParsedCatalog{
		revision:            data.clone()
		catalog:             catalog
		projectors:          projectors
		memory_capabilities: memory_capabilities
		metadata:            metadata
	}
	mut cache := parsed_catalog_cache
	mut mutex := cache.mutex
	mutex.@lock()
	cache.entries.put(key, entry)
	mutex.unlock()
	return entry
}

fn cached_catalog_from_data(data []u8) !(map[string]TypedTableSpec, map[string]AggregateProjectionDef, map[string]MemoryCapabilityDef, CatalogMetadata) {
	if data.len == 0 {
		return map[string]TypedTableSpec{}, map[string]AggregateProjectionDef{}, map[string]MemoryCapabilityDef{}, CatalogMetadata{}
	}
	entry := cached_catalog_from_data_readonly(data)!
	return entry.catalog.clone(), entry.projectors.clone(), entry.memory_capabilities.clone(), clone_catalog_metadata_shallow(entry.metadata)
}

@[heap]
struct CachedJournalOverlay {
	version ChunkIndexVersion
	overlay RepositoryJournalOverlay
}

@[heap]
struct JournalOverlayCache {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	entries core.FifoCache[&CachedJournalOverlay] = core.FifoCache[&CachedJournalOverlay]{
		capacity: 4
	}
}

const journal_overlay_cache = &JournalOverlayCache{}

fn load_cached_journal_overlay(path string) !(RepositoryJournalOverlay, bool) {
	$if linux || darwin {
		mut file := os.open(path) or {
			if os.is_not_exist(err) {
				return RepositoryJournalOverlay{}, true
			}
			return err
		}
		defer {
			file.close()
		}
		version := chunk_index_file_version(file.fd) or { return RepositoryJournalOverlay{}, false }
		if version.size > journal_open_limit {
			return RepositoryJournalOverlay{}, false
		}
		{
			mut cache := journal_overlay_cache
			mut mutex := cache.mutex
			mutex.@lock()
			if cached := cache.entries.get(path) {
				if cached.version == version {
					mutex.unlock()
					return cached.overlay, true
				}
			}
			mutex.unlock()
		}
		data := if version.size == 0 { []u8{} } else { file.read_bytes(int(version.size)) }
		after := chunk_index_file_version(file.fd) or { return RepositoryJournalOverlay{}, false }
		if after != version || u64(data.len) != version.size {
			return RepositoryJournalOverlay{}, false
		}
		overlay := parse_repository_journal_overlay(data)!
		mut cache := journal_overlay_cache
		mut mutex := cache.mutex
		mutex.@lock()
		cache.entries.put(path, &CachedJournalOverlay{
			version: version
			overlay: overlay
		})
		mutex.unlock()
		return overlay, true
	}
	return RepositoryJournalOverlay{}, false
}
