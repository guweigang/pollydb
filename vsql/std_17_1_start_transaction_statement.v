module vsql

import time

// ISO/IEC 9075-2:2016(E), 17.1, <start transaction statement>
//
// Start an SQL-transaction and set its characteristics.

pub enum TransactionIsolationLevel {
	read_committed
	repeatable_read
	serializable
	read_uncommitted
}

pub fn (level TransactionIsolationLevel) pg_str() string {
	return match level {
		.read_committed { 'read committed' }
		.repeatable_read { 'repeatable read' }
		.serializable { 'serializable' }
		.read_uncommitted { 'read uncommitted' }
	}
}

struct TransactionModes {
	isolation  ?TransactionIsolationLevel
	read_only  ?bool
	deferrable ?bool
}

fn merge_transaction_modes(base TransactionModes, next TransactionModes) TransactionModes {
	return TransactionModes{
		isolation:  if level := next.isolation { ?TransactionIsolationLevel(level) } else { base.isolation }
		read_only:  if ro := next.read_only { ?bool(ro) } else { base.read_only }
		deferrable: if def := next.deferrable { ?bool(def) } else { base.deferrable }
	}
}

interface IsolationAwareBackend {
mut:
	set_isolation_level(level TransactionIsolationLevel)
}

struct StartTransactionStatement {
	read_only     bool
	isolation     ?TransactionIsolationLevel
	deferrable    ?bool
	start_keyword bool
}

struct SetTransactionStatement {
	modes TransactionModes
}

struct ShowVariableStatement {
	name string
}

fn (stmt StartTransactionStatement) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()
	mut catalog := conn.catalog()

	match catalog.storage.transaction_state {
		.not_active {
			// All good, continue below.
		}
		.active {
			return sqlstate_25001()
		}
		.aborted {
			return sqlstate_25p02()
		}
	}

	// isolation_start registers the transaction, then transaction_state ensures
	// that future calls to isolation_start for individual operations use the
	// same isolation scope (the transaction).
	catalog.storage.isolation_start()!
	catalog.storage.transaction_state = .active
	conn.pg_set_read_only(stmt.read_only)
	conn.tx_isolation = stmt.isolation or { TransactionIsolationLevel.read_committed }
	conn.tx_has_executed = false

	// This would fail is a implicit or explicit transaction did not perform
	// cleanup.
	assert catalog.storage.transaction_pages.len == 0

	// TODO(elliotchance): Is this really needed? We should find a way to make
	//  sure implicit transactions erase this at the end of their used as well.
	catalog.storage.transaction_pages = map[int]bool{}

	return new_result_msg('START TRANSACTION', elapsed_parse, t.elapsed())
}

fn (stmt StartTransactionStatement) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	return sqlstate_42601('Cannot EXPLAIN START TRANSACTION')
}

fn (stmt SetTransactionStatement) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()
	status := conn.pg_transaction_status()
	if status == `E` {
		return sqlstate_25p02()
	}
	if status == `I` {
		// PostgreSQL emits a warning and succeeds with tag SET outside a transaction block.
		return new_result_msg('SET', elapsed_parse, t.elapsed())
	}
	if conn.tx_has_executed {
		return error_with_code('SET TRANSACTION ISOLATION LEVEL must be called before any query',
			sqlstate_to_int('25001'))
	}
	if level := stmt.modes.isolation {
		conn.tx_isolation = level
		mut catalog := conn.catalog()
		if mut backend := catalog.backend {
			if mut backend is IsolationAwareBackend {
				backend.set_isolation_level(level)
			}
		}
	}
	if ro := stmt.modes.read_only {
		conn.pg_set_read_only(ro)
	}
	return new_result_msg('SET', elapsed_parse, t.elapsed())
}

fn (stmt ShowVariableStatement) column_name() string {
	return stmt.name.to_lower_ascii()
}

fn (stmt ShowVariableStatement) describe() ![]Column {
	col_name := stmt.column_name()
	if col_name !in ['transaction_isolation', 'transaction_read_only', 'default_transaction_isolation',
		'default_transaction_read_only', 'standard_conforming_strings', 'server_version',
		'server_version_num'] {
		return error_with_code('unrecognized configuration parameter "${col_name}"', sqlstate_to_int('42704'))
	}
	return [Column{
		name: Identifier{ sub_entity_name: col_name.to_upper_ascii() }
		typ:  pg_text_type
	}]
}

fn (stmt ShowVariableStatement) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()
	cols := stmt.describe()!
	col_name := stmt.column_name()
	val := match col_name {
		'transaction_isolation' { conn.tx_isolation.pg_str() }
		'default_transaction_isolation' { 'read committed' }
		'transaction_read_only' { if conn.pg_read_only { 'on' } else { 'off' } }
		'default_transaction_read_only' { 'off' }
		'standard_conforming_strings' { 'on' }
		'server_version' { '16.6' }
		'server_version_num' { '160006' }
		else { '' }
	}
	mut row := Row{ data: { col_name.to_upper_ascii(): Value{ ...new_varchar_value(val), typ: pg_text_type } } }
	return new_result(cols, [row], elapsed_parse, t.elapsed())
}
