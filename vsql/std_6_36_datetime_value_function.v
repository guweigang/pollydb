module vsql

import time

// ISO/IEC 9075-2:2016(E), 6.36, <datetime value function>
//
// Specify a function yielding a value of type datetime.

type DatetimeValueFunction = CurrentDate
	| CurrentTime
	| CurrentTimestamp
	| LocalTime
	| LocalTimestamp

fn (e DatetimeValueFunction) pstr(params map[string]Value) string {
	return match e {
		CurrentDate { 'CURRENT_DATE' }
		CurrentTime { 'CURRENT_TIME(${e.prec})' }
		LocalTime { 'LOCALTIME(${e.prec})' }
		CurrentTimestamp { 'CURRENT_TIMESTAMP(${e.prec})' }
		LocalTimestamp { 'LOCALTIMESTAMP(${e.prec})' }
	}
}

fn (e DatetimeValueFunction) compile(mut c Compiler) !CompileResult {
	if c.check_expression {
		return sqlstate_42601('CHECK does not allow clock functions')
	}
	match e {
		CurrentDate {
			now, _ := c.conn.sql_clock()

			return CompileResult{
				run:          fn [now] (mut conn Connection, data Row, params map[string]Value) !Value {
					return new_date_value(now.strftime('%Y-%m-%d'))!
				}
				typ:          new_type('DATE', 0, 0)
				contains_agg: false
			}
		}
		CurrentTime {
			if e.prec > 6 {
				return sqlstate_42601('${DatetimeValueFunction(e).pstr(c.params)}: cannot have precision greater than 6')
			}

			// TODO(elliotchance): Remove this. This is a work around for a bug.
			//  https://github.com/vlang/v/issues/19748
			e2 := e

			return CompileResult{
				run:          fn [e2] (mut conn Connection, data Row, params map[string]Value) !Value {
					wall, offset := conn.sql_clock()
					return new_time_value(time_value(wall, e2.prec) + format_sql_time_zone_offset(offset))!
				}
				typ:          new_type('TIME WITH TIME ZONE', 0, 0)
				contains_agg: false
			}
		}
		CurrentTimestamp {
			if e.prec > 6 {
				return sqlstate_42601('${DatetimeValueFunction(e).pstr(c.params)}: cannot have precision greater than 6')
			}

			// TODO(elliotchance): Remove this. This is a work around for a bug.
			//  https://github.com/vlang/v/issues/19748
			e2 := e

			return CompileResult{
				run:          fn [e2] (mut conn Connection, data Row, params map[string]Value) !Value {
					wall, offset := conn.sql_clock()
					return new_timestamp_value(wall.strftime('%Y-%m-%d ') +
						time_value(wall, e2.prec) + format_sql_time_zone_offset(offset))!
				}
				typ:          new_type('TIMESTAMP WITH TIME ZONE', 0, 0)
				contains_agg: false
			}
		}
		LocalTime {
			if e.prec > 6 {
				return sqlstate_42601('${DatetimeValueFunction(e).pstr(c.params)}: cannot have precision greater than 6')
			}

			// TODO(elliotchance): Remove this. This is a work around for a bug.
			//  https://github.com/vlang/v/issues/19748
			e2 := e

			return CompileResult{
				run:          fn [e2] (mut conn Connection, data Row, params map[string]Value) !Value {
					wall, _ := conn.sql_clock()
					return new_time_value(time_value(wall, e2.prec))!
				}
				typ:          new_type('TIME WITHOUT TIME ZONE', 0, 0)
				contains_agg: false
			}
		}
		LocalTimestamp {
			if e.prec > 6 {
				return sqlstate_42601('${DatetimeValueFunction(e).pstr(c.params)}: cannot have precision greater than 6')
			}

			// TODO(elliotchance): Remove this. This is a work around for a bug.
			//  https://github.com/vlang/v/issues/19748
			e2 := e

			return CompileResult{
				run:          fn [e2] (mut conn Connection, data Row, params map[string]Value) !Value {
					wall, _ := conn.sql_clock()
					return new_timestamp_value(wall.strftime('%Y-%m-%d ') +
						time_value(wall, e2.prec))!
				}
				typ:          new_type('TIMESTAMP WITHOUT TIME ZONE', 0, 0)
				contains_agg: false
			}
		}
	}
}

fn (e DatetimeValueFunction) resolve_identifiers(conn &Connection, tables map[string]Table) !DatetimeValueFunction {
	return e
}

struct CurrentDate {}

struct CurrentTime {
	prec int
}

struct LocalTime {
	prec int
}

struct CurrentTimestamp {
	prec int
}

struct LocalTimestamp {
	prec int
}

fn time_value(wall time.Time, prec int) string {
	mut s := wall.strftime('%H:%M:%S')

	if prec > 0 {
		microseconds := left_pad(int(wall.nanosecond / 1000).str(), '0', 6)
		s += '.' + microseconds.substr(0, prec)
	}

	return s
}
