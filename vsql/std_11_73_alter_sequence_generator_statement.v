module vsql

import time

// ISO/IEC 9075-2:2016(E), 11.73, <alter sequence generator statement>
//
// Change the definition of an external sequence generator.

struct AlterSequenceGeneratorStatement {
	name          Identifier
	options       []SequenceGeneratorOption
	pg_set_value  ?i64
	pg_set_called bool
}

fn (stmt AlterSequenceGeneratorStatement) execute(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	t := start_timer()

	mut catalog := conn.catalog()
	name := conn.resolve_schema_identifier(stmt.name)!
	external := catalog.backend != none
	old_sequence := if mut backend := catalog.backend {
		backend.sequence_for_alter(name)!
	} else {
		catalog.storage.sequence(name)!
	}
	mut sequence := old_sequence.copy()
	mut restart := false
	mut restart_value := ?i64(none)
	mut c := Compiler{
		conn:   conn
		params: params
	}

	for option in stmt.options {
		match option {
			SequenceGeneratorStartWithOption {
				// Not possible.
			}
			SequenceGeneratorRestartOption {
				restart = true
				restart_value = none
				if v := option.restart_value {
					restart_value = v.compile(mut c)!.run(mut conn, Row{}, map[string]Value{})!.as_int()
				}
				if !external {
					sequence.current_value = (restart_value or { sequence.reset() }) - sequence.increment_by
				}
			}
			SequenceGeneratorIncrementByOption {
				sequence.increment_by = (option.increment_by.compile(mut c)!.run(mut conn,
					Row{}, map[string]Value{})!).as_int()

				// Since we increment the value after it's returned we need to correct
				// for the current value that takes into account the difference of the
				// new INCREMENT BY.
				if !external {
					sequence.current_value += (sequence.increment_by - old_sequence.increment_by) - 1
				}
			}
			SequenceGeneratorMinvalueOption {
				if v := option.min_value {
					sequence.min_value = (v.compile(mut c)!.run(mut conn, Row{}, map[string]Value{})!).as_int()
					sequence.has_min_value = true
				} else {
					sequence.has_min_value = false
				}
			}
			SequenceGeneratorMaxvalueOption {
				if v := option.max_value {
					sequence.max_value = (v.compile(mut c)!.run(mut conn, Row{}, map[string]Value{})!).as_int()
					sequence.has_max_value = true
				} else {
					sequence.has_max_value = false
				}
			}
			SequenceGeneratorCycleOption {
				sequence.cycle = option.cycle
			}
		}
	}

	if mut backend := catalog.backend {
		if value := stmt.pg_set_value {
			if (sequence.has_min_value && value < sequence.min_value)
				|| (sequence.has_max_value && value > sequence.max_value) {
				return error_with_code('setval value is out of the sequence bounds', sqlstate_to_int('22003'))
			}
			sequence.current_value = value
			sequence.pending = !stmt.pg_set_called
		} else if restart {
			sequence.current_value = restart_value or { sequence.reset() }
			sequence.pending = true
		}
		backend.alter_sequence(sequence)!
	} else {
		catalog.storage.update_sequence(old_sequence, sequence)!
	}

	return new_result_msg('ALTER SEQUENCE 1', elapsed_parse, t.elapsed())
}

fn (stmt AlterSequenceGeneratorStatement) explain(mut conn Connection, params map[string]Value, elapsed_parse time.Duration) !Result {
	return sqlstate_42601('Cannot EXPLAIN ALTER SEQUENCE')
}
