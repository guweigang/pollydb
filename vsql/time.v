// time.v contains functions for dealing with dates and times.

module vsql

import regex
import time
import time.tzdata as _

const second_period = i64(1000000)
const minute_period = 60 * second_period
const hour_period = 60 * minute_period
const day_period = 24 * hour_period
const month_period = 31 * day_period
const year_period = 12 * month_period

// When a precision is not specified by TIME or TIMESTAMP types we should use
// these defaults. These are layed out specifically in the SQL standard.
const default_time_precision = 0
const default_timestamp_precision = 6

// The SQL standard is pretty strict about the format for date and time
// literals. They express this through the grammar itself, but for simplicity
// and performance the lexer treats all strings the same.
//
// We need to emulate the grammar with a regex which is expressed as:
//
//   <unquoted timestamp string> ::=
//     <unquoted date string> <space> <unquoted time string>
//
//   <unquoted date string> ::= <date value>
//
//   <unquoted time string> ::= <time value> [ <time zone interval> ]
//
//   <date value> ::=
//     <years value> <minus sign> <months value> <minus sign> <days value>
//
//   <time value> ::=
//     <hours value> <colon> <minutes value> <colon> <seconds value>
//
//   <time zone interval> ::=
//     <sign> <hours value> <colon> <minutes value>
//
const unquoted_date_string = r'\d+\-\d+\-\d+'
const unquoted_time_string_with_time_zone = r'\d+:\d+:\d+(\.\d{1,6})?[-+]\d+:\d+'
const unquoted_time_string_without_time_zone = r'\d+:\d+:\d+(\.\d{1,6})?'
const unquoted_timestamp_with_time_zone_string = '^' + unquoted_date_string + r'\s' +
	unquoted_time_string_with_time_zone + '$'
const unquoted_timestamp_without_time_zone_string = '^' + unquoted_date_string + r'\s' +
	unquoted_time_string_without_time_zone + '$'

// parse_sql_time_zone_offset returns the signed offset in minutes for a SQL
// offset from -14:00 through +14:00.
pub fn parse_sql_time_zone_offset(value string) !i16 {
	if value.len != 6 || value[0] !in [`+`, `-`] || value[3] != `:` {
		return error('invalid SQL time zone offset')
	}
	for index in [1, 2, 4, 5] {
		if value[index] < `0` || value[index] > `9` {
			return error('invalid SQL time zone offset')
		}
	}
	hours := value[1..3].int()
	minutes := value[4..6].int()
	if minutes >= 60 || hours * 60 + minutes > 14 * 60 {
		return error('invalid SQL time zone offset')
	}
	offset := i16(hours * 60 + minutes)
	return if value[0] == `-` { -offset } else { offset }
}

// Time is the internal way that time is represented and provides other
// conversions such as to/from storage and to/from V's native time.Time.
pub struct Time {
pub mut:
	// typ.size is the precision (0 to 6)
	typ Type
	// Number of minutes from 00:00 (positive or negative)
	time_zone i16
	time_zone_remainder i8
	end_of_day bool
	infinity i8
	// Internal V time represenation.
	t time.Time
}

fn temporal_infinity(value string) i8 {
	return match value.trim_space().to_lower() {
		'infinity', '+infinity' { 1 }
		'-infinity' { -1 }
		else { 0 }
	}
}

fn (t Time) infinity_text() string {
	return if t.infinity < 0 { '-infinity' } else { 'infinity' }
}

// parse_sql_timetz_offset accepts PostgreSQL clock offsets in seconds east of UTC.
pub fn parse_sql_timetz_offset(value string) !i32 {
	if value.len < 3 || value[0] !in [`+`, `-`] {
		return error('invalid time with time zone offset')
	}
	text := value[1..]
	parts := if text.contains(':') {
		text.split(':')
	} else {
		if text.len !in [2, 4, 6] {
			return error('invalid time with time zone offset')
		}
		mut fields := []string{cap: text.len / 2}
		for i := 0; i < text.len; i += 2 {
			fields << text[i..i + 2]
		}
		fields
	}
	if parts.len > 3 || parts.any(it.len != 2 || !it.bytes().all(it >= `0` && it <= `9`)) {
		return error('invalid time with time zone offset')
	}
	hours := parts[0].int()
	minutes := if parts.len > 1 { parts[1].int() } else { 0 }
	seconds := if parts.len > 2 { parts[2].int() } else { 0 }
	if hours > 15 || minutes > 59 || seconds > 59 {
		return error('invalid time with time zone offset')
	}
	offset := i32(hours * 3600 + minutes * 60 + seconds)
	return if value[0] == `-` { -offset } else { offset }
}

fn (t Time) zone_seconds() i32 {
	return i32(t.time_zone) * 60 + i32(t.time_zone_remainder)
}

// This is an internal constructor, you will want to use new_timestamp_value
// (or similar others) to return the Value instead.
fn new_timestamp_from_string(s string) !Time {
	infinity := temporal_infinity(s)
	if infinity != 0 {
		return Time{typ: Type{typ: .is_timestamp_without_time_zone}, infinity: infinity}
	}
	expects_time_zone := s.len > 6 && (s[s.len - 6] == `+` || s[s.len - 6] == `-`)

	mut re := regex.regex_opt(match expects_time_zone {
		true { unquoted_timestamp_with_time_zone_string }
		false { unquoted_timestamp_without_time_zone_string }
	}) or { return error('cannot compile regex for timestamp: ${err}') }
	if !re.matches_string(s) {
		return sqlstate_42601("TIMESTAMP '${s}' is not valid")
	}

	mut time_zone := i16(0)
	mut to_parse := s
	if expects_time_zone {
		time_zone = parse_sql_time_zone_offset(s[s.len - 6..]) or {
			return sqlstate_42601("TIMESTAMP '${s}' is not valid")
		}

		// If we don't trim off the time zone, V will try and interpret it but
		// we don't want that because we handle the time zone separately.
		to_parse = s.substr(0, s.len - 6)
	}

	mut typ := Type{
		typ:  if expects_time_zone {
			.is_timestamp_with_time_zone
		} else {
			.is_timestamp_without_time_zone
		}
		size: if to_parse.contains('.') { u8(to_parse.len - to_parse.index_u8(`.`)) - 1 } else { 0 }
	}

	// Parse the wall clock as UTC because the SQL offset is tracked separately.
	parsed := time.parse_iso8601(to_parse + 'Z') or {
		// Preserve the existing timestamp normalization for overflowing seconds.
		seconds_at := to_parse.last_index(':') or { return sqlstate_42601("TIMESTAMP '${s}' is not valid") }
		seconds_end := if dot := to_parse.index('.') { dot } else { to_parse.len }
		seconds := to_parse[seconds_at + 1..seconds_end].int()
		if seconds < 60 {
			return sqlstate_42601("TIMESTAMP '${s}' is not valid")
		}
		base := time.parse_iso8601(to_parse[..seconds_at + 1] + '00' + to_parse[seconds_end..] + 'Z') or {
			return sqlstate_42601("TIMESTAMP '${s}' is not valid")
		}
		base.add_seconds(seconds)
	}
	return Time{typ: typ, time_zone: time_zone, t: parsed}
}

// This is an internal constructor, you will want to use new_time_value
// (or similar others) to return the Value instead.
fn new_time_from_string(s string) !Time {
	mut clock := s.trim_space()
	mut zone := i32(0)
	mut zoned := false
	for i, ch in clock.bytes() {
		if ch in [`+`, `-`] {
			zone = parse_sql_timetz_offset(clock[i..]) or {
				return sqlstate_42601("TIME '${s}' is not valid")
			}
			clock = clock[..i].trim_space()
			zoned = true
			break
		}
	}
	end_of_day := clock.starts_with('24:00:00') && (clock.len == 8
		|| (clock[8] == `.` && clock[9..].bytes().all(it == `0`)))
	if end_of_day {
		clock = '00' + clock[2..]
	}
	mut t := new_timestamp_from_string('1970-01-01 ${clock}') or {
		return sqlstate_42601("TIME '${s}' is not valid")
	}
	if !end_of_day && clock.starts_with('24:') {
		return sqlstate_42601("TIME '${s}' is not valid")
	}
	t.typ.typ = if zoned { .is_time_with_time_zone } else { .is_time_without_time_zone }
	t.time_zone = i16(zone / 60)
	t.time_zone_remainder = i8(zone % 60)
	t.end_of_day = end_of_day
	return t
}

// This is an internal constructor, you will want to use new_date_value
// (or similar others) to return the Value instead.
fn new_date_from_string(s string) !Time {
	infinity := temporal_infinity(s)
	if infinity != 0 {
		return Time{typ: Type{typ: .is_date}, infinity: infinity}
	}
	// The easiest way to parse it is as a normal timestamp with a dummy time
	// part.
	mut t := new_timestamp_from_string('${s} 00:00:00') or {
		return sqlstate_42601("DATE '${s}' is not valid")
	}

	t.typ.typ = .is_date

	return t
}

fn new_time_from_components(typ Type, year int, month int, day int, hour int, minute int, second int, microsecond int, time_zone i16) Time {
	return Time{typ: typ, time_zone: time_zone, t: time.new(time.Time{
		year:       year
		month:      month
		day:        day
		hour:       hour
		minute:     minute
		second:     second
		nanosecond: microsecond * 1000
	})}
}

fn new_time_from_bytes(typ Type, bytes []u8) Time {
	mut buf := new_bytes(bytes)
	mut ts_i64 := buf.read_i64()
	if ts_i64 == min_i64 || ts_i64 == max_i64 {
		return Time{typ: typ, infinity: if ts_i64 == min_i64 { -1 } else { 1 }}
	}
	if typ.typ in [.is_time_without_time_zone, .is_time_with_time_zone] && ts_i64 < 0 {
		// The legacy clock encoding is positive. Keep its field width and use
		// negative values for 24:00 and offsets with second precision.
		packed := -1 - ts_i64
		micros := packed / 115200
		zone := i32(packed % 115200 - 57600)
		mut clock := new_time_from_components(typ, 1970, 1, 1, int((micros % day_period) / hour_period),
			int(micros % hour_period / minute_period), int(micros % minute_period / second_period),
			int(micros % second_period), i16(zone / 60))
		clock.time_zone_remainder = i8(zone % 60)
		clock.end_of_day = micros == day_period
		return clock
	}

	year := int(ts_i64 / year_period)
	ts_i64 -= year * year_period

	month := int(ts_i64 / month_period)
	ts_i64 -= month * month_period

	day := int(ts_i64 / day_period)
	ts_i64 -= day * day_period

	hour := int(ts_i64 / hour_period)
	ts_i64 -= hour * hour_period

	minute := int(ts_i64 / minute_period)
	ts_i64 -= minute * minute_period

	second := int(ts_i64 / second_period)
	ts_i64 -= second * second_period

	mut time_zone := i16(0)
	if typ.typ == .is_time_with_time_zone || typ.typ == .is_timestamp_with_time_zone {
		time_zone = buf.read_i16()
	}

	return new_time_from_components(typ, year, month, day, hour, minute, second, int(ts_i64),
		time_zone)
}

// bytes returns the storage representation of the Time. The number of bytes
// used depends on the type, where combinations produce the sum of:
//
//   date = 4 bytes
//   time = 4 bytes
//   time zone = 2 bytes
//
// A Time is stored as a modulo of the respective parts (rather than in
// continuous form such as epoch seconds). This makes it faster to store an
// retrieve but cannot be used in calculations directly.
//
// It's also worth nothing that the SQL standard does not permit for fractional
// minute time zones. These are not used anymore, but for historical reason
// (even as recent as 1972) some time zones had a seconds component. Trying to
// use seconds in the time zone will result in a syntax error since the standard
// treats a timestamp as grammar. It will be up to you how to decide to round
// the time zone to whole minutes in these cases.
fn (t Time) bytes() []u8 {
	mut buf := new_empty_bytes()
	encoded := if t.infinity < 0 { min_i64 } else if t.infinity > 0 { max_i64 }
		else if t.end_of_day || t.time_zone_remainder != 0 {
			-1 - (t.time_i64() * 115200 + i64(t.zone_seconds()) + 57600)
		} else { t.i64() }
	buf.write_i64(encoded)

	if t.typ.typ == .is_time_with_time_zone || t.typ.typ == .is_timestamp_with_time_zone {
		buf.write_i16(t.time_zone)
	}

	return buf.bytes()
}

// i64 returns the canonical integer representation of a specific millisecond
// in time.
//
// Considering that the highest precision for seconds the SQL standard permits
// is 6 (that's microseconds) we can store any timestamp in an i64 with plenty
// of room to spare:
//
//   2^63 / (1e6 * 60 * 60 * 24 * 31 * 12) ~= 286967 years
//
// Unfortunatly, even with this ridiculous range of years we do not have enough
// spare digits to also encode the time zone (without reducing the years to
// around 400, even ultilizing the full 64 bits). So we store the timezone
// separate.
fn (t Time) i64() i64 {
	return t.date_i64() + t.time_i64()
}

// See i64() for details.
fn (t Time) time_i64() i64 {
	if t.end_of_day {
		return day_period
	}
	return t.t.hour * hour_period + t.t.minute * minute_period + t.t.second * second_period +
		int(t.t.nanosecond / 1000)
}

fn (t Time) round_clock(precision int) Time {
	mut unit := i64(1)
	for _ in precision .. 6 {
		unit *= 10
	}
	micros := t.time_i64()
	rounded := (micros + unit / 2) / unit * unit
	return Time{
		...t
		t: t.t.add(time.Duration((rounded - micros) * 1000))
		end_of_day: rounded == day_period
	}
}

// See i64() for details.
fn (t Time) date_i64() i64 {
	return t.t.year * year_period + t.t.month * month_period + t.t.day * day_period
}

// Returns the Time formatted based on its type.
fn (t Time) str() string {
	if t.infinity != 0 {
		return t.infinity_text()
	}
	return match t.typ.typ {
		.is_timestamp_with_time_zone, .is_timestamp_without_time_zone {
			t.str_full_timestamp(t.typ.size, true, false)
		}
		.is_time_with_time_zone, .is_time_without_time_zone {
			t.str_full_time(t.typ.size, true, false)
		}
		.is_date {
			t.str_date()
		}
		else {
			// Not possible.
			''
		}
	}
}

// str_date returns the date portion, such as '2022-06-30'.
fn (t Time) str_date() string {
	return t.t.strftime('%Y-%m-%d')
}

// str_time returns the time portion, such as '12:34:56'. This does not include
// fractional seconds or time zone information.
fn (t Time) str_time() string {
	if t.end_of_day {
		return '24:00:00'
	}
	return t.t.strftime('%H:%M:%S')
}

// str_full_time returns the time, fractional seconds (rounded to prec) and time
// zone information (if included).
//
// If allow_time_zone is false, the time zone information will never be included
// in the output. Otherwise the time zone will be optionally included depending
// on the type.
//
// See str_time_zone for details about sql_formatting.
fn (t Time) str_full_time(prec int, allow_time_zone bool, sql_formatting bool) string {
	return t.str_time() + t.str_fractional_seconds(prec) +
		t.str_time_zone(allow_time_zone, sql_formatting)
}

// str_full_timestamp works the same way as str_full_time but also includes the
// date portion.
//
// See str_time_zone for details about sql_formatting.
fn (t Time) str_full_timestamp(prec int, allow_time_zone bool, sql_formatting bool) string {
	return t.str_date() + if sql_formatting {
		' '
	} else {
		'T'
	} + t.str_full_time(prec, allow_time_zone, sql_formatting)
}

// str_fractional_seconds returns the fractional seconds which can either be
// empty for zero size or include the proceeding decimal and be zero padded to
// the size, such as '.123000'.
//
// This function takes a prec to allow for external rounding. For normal
// formatting you should pass in the current type precision.
fn (t Time) str_fractional_seconds(prec int) string {
	if prec == 0 {
		return ''
	}

	// The first six digits are the microseconds, including leading zeroes.
	digits := left_pad(int(t.t.nanosecond / 1000).str(), '0', 6)
	return '.' + digits[..prec]
}

// str_time_zone returns an empty string when not part of the type (ie. WITHOUT
// TIME ZONE) or the encoded time zone, such as '+0500'.
//
// If allow_time_zone is false, the time zone information will never be included
// in the output. Otherwise the time zone will be optionally included depending
// on the type.
//
// If sql_formatting is true, a ':' will be placed between the hours and
// minutes. This is rather annoying thing (as I best understand it, I may be
// wrong) that *receiving* a time zone need to be like '+05:00' but *formatting*
// a time zone must be in '+0500'. Because this function is used to format a
// time zone that will do back into another value we need it to do both
// depending on the situation.
fn (t Time) str_time_zone(allow_time_zone bool, sql_formatting bool) string {
	if !allow_time_zone {
		return ''
	}

	if t.typ.typ != .is_time_with_time_zone && t.typ.typ != .is_timestamp_with_time_zone {
		return ''
	}

	mut s := ''
	offset := t.zone_seconds()
	negative := offset < 0
	mut time_zone := offset
	if negative {
		time_zone *= -1
	}

	if !negative {
		s += '+'
	} else {
		s += '-'
	}

	hours := time_zone / 3600
	minutes := time_zone / 60 % 60
	seconds := time_zone % 60

	if hours < 10 {
		s += '0${hours}'
	} else {
		s += '${hours}'
	}

	if sql_formatting {
		s += ':'
	}

	if minutes < 10 {
		s += '0${minutes}'
	} else {
		s += '${minutes}'
	}
	if seconds != 0 {
		s += if sql_formatting { ':' } else { '' }
		s += left_pad(seconds.str(), '0', 2)
	}

	return s
}

fn time_zone_value(conn &Connection) string {
	_, offset := conn.sql_clock()
	return format_sql_time_zone_offset(offset)
}

fn format_sql_time_zone_offset(minutes i16) string {
	mut offset := int(minutes)
	mut s := ''

	if offset < 0 {
		s += '-'
		offset *= -1
	} else {
		s += '+'
	}

	s += left_pad(int(offset / 60).str(), '0', 2) + ':' + left_pad(int(offset % 60).str(), '0', 2)

	return s
}

fn local_sql_clock() fn () (time.Time, i16) {
	location := time.load_location('Local') or { return default_now }
	return sql_clock_for_location(location)
}

fn sql_clock_for_location(location &time.Location) fn () (time.Time, i16) {
	return fn [location] () (time.Time, i16) {
		return sql_clock_at(time.utc(), location) or { default_now() }
	}
}

fn sql_clock_at(instant time.Time, location &time.Location) !(time.Time, i16) {
	local := instant.in(location)!
	zone := local.zone()!
	return local, i16(zone.offset / 60)
}

fn default_now() (time.Time, i16) {
	instant := time.utc()
	local := instant.local()
	return local, i16((local.local_unix() - instant.unix()) / 60)
}
