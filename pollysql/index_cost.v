module pollysql

import storage

// A single available index needs no estimates. With competing indexes,
// compare the full ranges because a residual filter may reject every row.
fn (mut backend PollyBackend) choose_sql_scan(spec storage.TypedTableSpec, candidates []SqlIndexScan) ?SqlIndexScan {
	if candidates.len == 0 { return none }
	if candidates.len == 1 { return candidates[0] }
	mut best := 0
	mut fallback := 0
	mut best_entries := 0
	mut best_work := max_i64
	mut measured := true
	for i, candidate in candidates {
		if candidate.rank > candidates[fallback].rank { fallback = i }
		if !measured { continue }
		count := if backend.read_only {
			backend.db.sql_index_batch_count(backend.read_head, spec.table, candidate.index, candidate.batch) or {
				measured = false
				continue
			}
		} else {
			backend.tx.sql_index_batch_count(spec, candidate.index, candidate.batch) or {
				measured = false
				continue
			}
		}
		// SQL requests complete rows. Keys and projected payloads both
		// need a primary lookup until the SQL projection is pushed down.
		work := if candidate.index.stores_full_row() { i64(count) } else { i64(count) * 2 }
		if work < best_work || (work == best_work && candidate.rank > candidates[best].rank) {
			best = i
			best_work = work
			best_entries = count
		}
	}
	if !measured { return candidates[fallback] }
	return SqlIndexScan{ ...candidates[best], entries: best_entries }
}

fn (scan SqlIndexScan) cost_note() string {
	if scan.entries < 0 { return '' }
	lookups := if scan.index.stores_full_row() { 0 } else { scan.entries }
	return ' ENTRIES ${scan.entries} BASE LOOKUPS ${lookups}'
}
