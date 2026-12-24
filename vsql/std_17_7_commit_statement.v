module vsql

import time

// ISO/IEC 9075-2:2016(E), 17.7, <commit statement>
//
// Terminate the current SQL-transaction with commit.

struct CommitStatement {
	message ?BranchCommit
}

pub type CommitMessageHandler = fn (string) !

pub fn (mut conn Connection) set_commit_message_handler(handler CommitMessageHandler) {
	conn.commit_message_handler = handler
}

fn (stmt CommitStatement) apply_commit_message(conn &Connection, params map[string]Value) ! {
	if message := stmt.message {
		handler := conn.commit_message_handler or {
			return error_with_code('COMMIT MESSAGE requires the pollytree engine', sqlstate_to_int('0A000'))
		}
		handler(message.text(params)!)!
	}
}

fn (stmt CommitStatement) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	stmt.apply_commit_message(conn, params)!
	t := start_timer()
	mut catalog := conn.catalog()

	match catalog.storage.transaction_state {
		.not_active {
			return sqlstate_2d000()
		}
		.active {
			// All good, continue below.
		}
		.aborted {
			return sqlstate_25p02()
		}
	}

	for page_number, _ in catalog.storage.transaction_pages {
		mut page := catalog.storage.btree.pager.fetch_page(page_number)!
		for obj in page.objects() {
			// Only remove the now expired records.
			if obj.xid == catalog.storage.transaction_id {
				page.delete(obj.key, catalog.storage.transaction_id)
			}
		}

		catalog.storage.btree.pager.store_page(page_number, page)!
	}

	// We do the reverse of start_transation where we disable the active
	// transaction before calling isolation_end.
	catalog.storage.transaction_state = .not_active
	catalog.storage.isolation_end()!

	// We can erase these now.
	catalog.storage.transaction_pages = map[int]bool{}
	conn.reset_transaction_state()

	return new_result_msg('COMMIT', elapsed_parse, t.elapsed())
}

fn (stmt CommitStatement) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	return sqlstate_42601('Cannot EXPLAIN COMMIT')
}
