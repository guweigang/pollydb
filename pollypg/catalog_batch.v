module pollypg

import core
import vsql

const catalog_search_path_probe = 'set local search_path = pg_catalog, pg_temp'

fn is_catalog_search_path_probe(statement string) bool {
	path := pg_browser_normalize(statement).to_lower_ascii()
	if path == catalog_search_path_probe {
		return true
	}
	prefix := 'set local search_path = pg_catalog, "'
	suffix := '", pg_temp'
	if !path.starts_with(prefix) || !path.ends_with(suffix) || path.len <= prefix.len + suffix.len {
		return false
	}
	return !path[prefix.len..path.len - suffix.len].replace('""', '').contains('"')
}

struct PgCatalogBatchStep {
	search_path bool
	startup     ?PgStartupStatement
	browser     ?PgBrowserProbe
	object      ?PgObjectListing
	sql         string
}

struct PgCatalogBatch {
	steps   []PgCatalogBatchStep
	startup bool
	table   ?PgTableListing
}

fn pg_catalog_batch(mut db vsql.Connection, database string, source string, identity PgObjectCatalogIdentity, mut cache core.FifoCache[PgCatalogBatch]) !PgwireReply {
	batch := cache.get(source) or {
		parsed := parse_pg_catalog_batch(source)!
		if parsed.steps.len == 0 {
			return PgwireReply{}
		}
		if source.len <= 32 * 1024 {
			cache.put(source, parsed)
		}
		parsed
	}
	db.pg_begin_catalog_audit()
	reply := batch.execute(mut db, database, identity) or {
		db.pg_finish_catalog_audit()!
		return err
	}
	db.pg_finish_catalog_audit()!
	return reply
}

// A scoped catalog batch holds syntax and probe arguments only. Reads run
// against each execution's current snapshot and permissions.
fn parse_pg_catalog_batch(source string) !PgCatalogBatch {
	prefix := source.all_before(';')
	startup := pg_browser_normalize(prefix).to_lower_ascii() == pg_startup_current_schema
	if (!startup && !is_catalog_search_path_probe(prefix)) || !source.contains(';') {
		return PgCatalogBatch{}
	}
	tail := source.all_after(';').trim_space().trim_right(';')
	// The two sidebar listing probes can be recognized from their shapes.
	// SQL with additional statements or semicolons in literals uses the lexer.
	table := if !startup && !tail.contains(';') { pg_direct_table_listing(tail) } else { none }
	statements := if table != none {
		[prefix, tail]
	} else {
		vsql.pg_catalog_batch_statements(source)!
	}
	if statements.len < 2 {
		return PgCatalogBatch{}
	}
	mut steps := []PgCatalogBatchStep{cap: statements.len}
	for statement in statements {
		if is_catalog_search_path_probe(statement) {
			steps << PgCatalogBatchStep{ search_path: true }
			continue
		}
		if table != none {
			steps << PgCatalogBatchStep{}
			continue
		}
		if probe := pg_startup_statement(statement) {
			steps << PgCatalogBatchStep{ startup: probe }
			continue
		}
		if startup && pg_browser_normalize(statement).to_lower_ascii() != pg_startup_optional_catalogs {
			return PgCatalogBatch{}
		}
		if probe := pg_browser_probe(statement) {
			steps << PgCatalogBatchStep{ browser: probe }
		} else if probe := pg_object_listing_probe(statement) {
			steps << PgCatalogBatchStep{ object: probe }
		} else {
			steps << PgCatalogBatchStep{ sql: pg_simple_query(statement) }
		}
	}
	return PgCatalogBatch{ steps: steps, startup: startup, table: table }
}

fn (batch PgCatalogBatch) execute(mut db vsql.Connection, database string, identity PgObjectCatalogIdentity) !PgwireReply {
	status := db.pg_transaction_status()
	if status == `E` {
		return pg_error('25P02', 'current transaction is aborted')
	}
	if probe := batch.table {
		if probe.temporary {
			// There are no temporary relations to read from storage.
			rows := pg_read_table_listing(mut db, probe) or {
				db.abort_pg_transaction()
				return PgwireReply{ results: [PgwireReply{ tag: 'SET' }, pgwire_error_reply(err)] }
			}
			return PgwireReply{ results: [PgwireReply{ tag: 'SET' }, rows] }
		}
	}
	mut schema := db.current_schema_name()
	mut saved_schema := schema
	owned := status == `I`
	scoped := owned && db.pg_begin_catalog_snapshot()!
	if owned && !scoped {
		db.query('BEGIN')!
		db.pg_set_read_only(true)
	}
	defer {
		if scoped {
			db.pg_end_catalog_snapshot()
		} else if owned {
			db.query('ROLLBACK') or {}
		}
		db.pg_restore_catalog_search_path(schema)
	}
	mut results := []PgwireReply{}
	mut browser := PgBrowserCatalog{}
	for step in batch.steps {
		if step.search_path {
			db.pg_set_catalog_search_path()
			results << PgwireReply{ tag: 'SET' }
			continue
		}
		reply := if probe := batch.table {
			pg_read_table_listing(mut db, probe)
		} else {
			step.read(mut db, database, mut browser, identity)
		} or {
			db.abort_pg_transaction()
			results << pgwire_error_reply(err)
			return PgwireReply{ results: results }
		}
		results << reply
		if batch.startup {
			if probe := step.startup {
				if probe.kind == .set_config_schema || probe.kind == .set_search_path {
					saved_schema = db.current_schema_name()
				}
			}
		}
	}
	schema = saved_schema
	return PgwireReply{ results: results }
}

fn (step PgCatalogBatchStep) read(mut db vsql.Connection, database string, mut browser PgBrowserCatalog, identity PgObjectCatalogIdentity) !PgwireReply {
	if probe := step.startup {
		return pg_startup_reply(mut db, database, probe)
	}
	if probe := step.browser {
		return browser.read(mut db, probe)
	}
	if probe := step.object {
		return pg_read_object_listing(mut db, probe, identity)
	}
	mut prepared := db.prepare(step.sql)!
	if !prepared.is_pg_catalog_batch_read() {
		return pg_error('0A000', 'only queries are supported in a scoped catalog batch')
	}
	mut result := prepared.query({})!
	return pgwire_result(mut result, prepared)
}
