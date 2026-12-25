module main

import json2
import os
import pollypg
import pollysql
import storage
import strconv
import time
import vsql

$if gcboehm ? {
	@[c_extern]
	fn C.GC_set_force_unmap_on_gcollect(i32)
	@[c_extern]
	fn C.GC_set_free_space_divisor(uint)
	@[c_extern]
	fn C.GC_get_gc_no() uint
	@[c_extern]
	fn C.GC_get_heap_usage_safe(pheap_size &uint, pfree_bytes &uint, punmapped_bytes &uint, pbytes_since_gc &uint, ptotal_bytes &uint)
}

struct GcMemoryStats {
	heap_bytes        u64
	free_bytes        u64
	live_bytes        u64
	unmapped_bytes    u64
	bytes_since_gc    u64
	total_alloc_bytes u64
	gc_count          u64
	divisor           int
}

struct CacheMemoryStats {
	chunk_index_entries       int
	published_catalog_entries int
	parsed_catalog_entries    int
	sql_check_entries         int
	row_lock_buckets          int
}

struct MemoryDiagnostics {
	gc     GcMemoryStats
	pgwire pollypg.PgwireRuntimeStats
	caches CacheMemoryStats
}

fn env_int_bounded(name string, default_value int, min_value int, max_value int) int {
	raw := os.getenv(name).trim_space()
	if raw == '' {
		return default_value
	}
	parsed := strconv.atoi(raw) or { return default_value }
	if parsed < min_value || parsed > max_value {
		return default_value
	}
	return parsed
}

fn configured_gc_divisor() int {
	return env_int_bounded('POLLYD_GC_FREE_SPACE_DIVISOR', 16, 1, 32)
}

fn gc_collect_and_unmap() {
	vsql.clear_parser_stack_pool()
	// With GC_set_force_unmap_on_gcollect(1), blocks freed during the first
	// collection have hb_last_reclaimed == GC_gc_no and are unmapped on the
	// following collection when (GC_gc_no - hb_last_reclaimed) >= 1.
	gc_collect()
	gc_collect()
}

fn init_gc_tuning() {
	$if gcboehm ? {
		// Force full collections to unmap empty heap blocks immediately instead
		// of waiting MUNMAP_THRESHOLD (7) collections, and tighten heap growth.
		C.GC_set_force_unmap_on_gcollect(1)
		C.GC_set_free_space_divisor(uint(configured_gc_divisor()))
	}
}

fn gc_memory_snapshot() GcMemoryStats {
	divisor := configured_gc_divisor()
	$if gcboehm ? {
		mut heap_size := uint(0)
		mut free_bytes := uint(0)
		mut unmapped := uint(0)
		mut bytes_since_gc := uint(0)
		mut total_bytes := uint(0)
		C.GC_get_heap_usage_safe(&heap_size, &free_bytes, &unmapped, &bytes_since_gc, &total_bytes)
		live := if heap_size >= free_bytes { heap_size - free_bytes } else { uint(0) }
		return GcMemoryStats{
			heap_bytes:        u64(heap_size)
			free_bytes:        u64(free_bytes)
			live_bytes:        u64(live)
			unmapped_bytes:    u64(unmapped)
			bytes_since_gc:    u64(bytes_since_gc)
			total_alloc_bytes: u64(total_bytes)
			gc_count:          u64(C.GC_get_gc_no())
			divisor:           divisor
		}
	}
	return GcMemoryStats{ divisor: divisor }
}

fn collect_memory_diagnostics(trigger_gc bool) string {
	if trigger_gc {
		gc_collect_and_unmap()
	}
	report := MemoryDiagnostics{
		gc:     gc_memory_snapshot()
		pgwire: pollypg.runtime_stats()
		caches: CacheMemoryStats{
			chunk_index_entries:       storage.chunk_index_cache_len()
			published_catalog_entries: storage.published_catalog_cache_len()
			parsed_catalog_entries:    storage.parsed_catalog_cache_len()
			sql_check_entries:         storage.sql_check_cache_len()
			row_lock_buckets:          pollysql.row_lock_bucket_count()
		}
	}
	return json2.encode(report)
}

fn start_idle_gc_reclaimer() {
	idle_seconds := env_int_bounded('POLLYD_GC_IDLE_SECONDS', 10, 0, 3600)
	if idle_seconds == 0 {
		return
	}
	spawn run_idle_gc_reclaimer(i64(idle_seconds) * 1000)
}

fn run_idle_gc_reclaimer(idle_ms i64) {
	mut last_reclaimed_requests := u64(0)
	mut initial_reclaimed := false
	for {
		time.sleep(200 * time.millisecond)
		pg := pollypg.runtime_stats()
		now := time.now().unix_milli()
		gc_stats := gc_memory_snapshot()
		idle_elapsed := if pg.last_activity_unix_ms > 0 {
			now - pg.last_activity_unix_ms
		} else {
			idle_ms
		}
		if idle_elapsed < idle_ms {
			if gc_stats.heap_bytes >= 48 * 1024 * 1024
				&& (gc_stats.free_bytes >= 12 * 1024 * 1024
				|| gc_stats.bytes_since_gc >= 8 * 1024 * 1024
				|| gc_stats.heap_bytes >= 72 * 1024 * 1024) {
				gc_collect_and_unmap()
			}
			continue
		}
		has_new_activity := pg.total_requests != last_reclaimed_requests
		if !has_new_activity && initial_reclaimed {
			continue
		}
		if has_new_activity || gc_stats.heap_bytes >= 32 * 1024 * 1024 {
			gc_collect_and_unmap()
			last_reclaimed_requests = pg.total_requests
			initial_reclaimed = true
		}
	}
}
