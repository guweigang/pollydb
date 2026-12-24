module vsql

import time

// ISO/IEC 9075-2:2016(E), 17.8, <rollback statement>
//
// Terminate the current SQL-transaction with rollback, or rollback all actions
// affecting SQL-data and/or schemas since the establishment of a savepoint.

struct RollbackStatement {
}

fn (stmt RollbackStatement) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()
	mut catalog := conn.catalog()

	if catalog.storage.transaction_state == .not_active {
		return sqlstate_2d000()
	}
	catalog.rollback_storage_transaction()!
	conn.reset_transaction_state()
	return new_result_msg('ROLLBACK', elapsed_parse, t.elapsed())
}

fn (mut catalog CatalogConnection) rollback_storage_transaction() ! {
	tid := catalog.storage.transaction_id
	// Splitting a B-tree page may move an in-flight row to a different leaf.
	// Rollback must remove newer versions and restore the previous versions.
	for page_number in 0 .. catalog.storage.btree.pager.total_pages() {
		mut page := catalog.storage.btree.pager.fetch_page(page_number)!
		if page.kind != kind_leaf {
			continue
		}
		mut changed := false
		for object in page.objects() {
			if object.tid == tid {
				changed = page.delete(object.key, tid) || changed
			} else if object.xid == tid {
				changed = page.expire(object.key, object.tid, 0) || changed
			}
		}
		if changed {
			catalog.storage.btree.pager.store_page(page_number, page)!
		}
	}
	catalog.storage.transaction_pages.clear()
	catalog.storage.transaction_state = .not_active
	catalog.transaction_writes = false
	catalog.storage.isolation_end()!
}

fn (stmt RollbackStatement) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	return sqlstate_42601('Cannot EXPLAIN ROLLBACK')
}
