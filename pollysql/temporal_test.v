module pollysql

import os
import storage
import time

fn test_named_time_zones_and_large_offsets_round_trip() ! {
	mut database := storage.MemoryDatabase.new('main')!
	mut sql := open_memory(mut database, 'main')!
	defer {
		sql.close()
	}
	sql.set_time_zone('Pacific/Chatham')!
	_, offset := sql.sql_clock()
	assert offset in [i16(765), i16(825)]
	sql.query('CREATE TABLE events (id BIGINT PRIMARY KEY, clock TIME WITH TIME ZONE, observed TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP)')!
	sql.query("INSERT INTO events (id, clock) VALUES (1, TIME '12:30:00+14:00')")!
	mut result := sql.query('SELECT clock, observed FROM events')!
	row := result.next() or { panic('missing time zone row') }
	assert row.get('CLOCK')!.str() == '12:30:00+1400'
	observed := row.get('OBSERVED')!.str()
	assert observed.ends_with('+1245') || observed.ends_with('+1345')
}

fn test_sql_temporal_columns_round_trip_with_native_writes() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-temporal-${os.getpid()}-${time.now().unix_nano()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut sql := open(root, 'main', 'main')!
	defer {
		sql.close()
	}
	sql.query('CREATE TABLE events (id BIGINT, event_day DATE, clock TIME(3), offset_clock TIME(6) WITH TIME ZONE, local_ts TIMESTAMP(4) WITHOUT TIME ZONE, observed TIMESTAMP(6) WITH TIME ZONE, PRIMARY KEY (id))')!
	sql.query("INSERT INTO events VALUES (1, DATE '2024-02-29', TIME '12:01:02.003987', TIME '16:42:31.000007-00:30', TIMESTAMP '2024-02-29 00:02:03.009876', TIMESTAMP '2024-03-01 00:15:00.000009+01:00')")!
	sql.close()

	db = storage.open_database(root, 'main')!
	defer {
		db.close_without_checkpoint()
	}
	spec := db.table_spec('EVENTS')!
	assert spec.table.column('EVENT_DAY')!.sql_temporal_kind == .date
	assert spec.table.column('OFFSET_CLOCK')!.sql_temporal_kind == .time_with_time_zone
	assert spec.table.column('LOCAL_TS')!.sql_temporal_precision == 4
	session := db.open_session('main')!
	rows := session.scan_table(mut db, 'EVENTS', 0)!
	assert rows.len == 1
	stored := rows[0].data
	assert stored.get('CLOCK')! == storage.ColumnValue('12:01:02.003')
	assert stored.get('OFFSET_CLOCK')! == storage.ColumnValue('16:42:31.000007-00:30')
	assert stored.get('LOCAL_TS')! == storage.ColumnValue('2024-02-29 00:02:03.0098')
	assert stored.get('OBSERVED')! == storage.ColumnValue('2024-03-01 00:15:00.000009+01:00')

	cfg := storage.ChunkConfig.default()
	meta := storage.CommitMeta{ message: 'native date and time row' }
	mut added := storage.TypedRowData.new()
	added.set('ID', i64(2))
	added.set('EVENT_DAY', '2024-02-30')
	added.set('OBSERVED', '2024-02-29 23:15:00.000009+00:00')
	mut invalid := false
	session.put_row(mut db, 'EVENTS', 'native'.bytes(), added, cfg, meta) or {
		invalid = err.msg().contains('invalid date')
	}
	assert invalid
	added.set('EVENT_DAY', '2024-02-29')
	session.put_row(mut db, 'EVENTS', 'native'.bytes(), added, cfg, meta)!

	sql = open(root, 'main', 'main')!
	mut result := sql.query("SELECT id, event_day, offset_clock, local_ts, observed FROM events WHERE observed = TIMESTAMP '2024-02-29 23:15:00.000009+00:00' ORDER BY id")!
	first := result.next() or { panic('missing SQL row') }
	assert first.get_int('ID')! == 1
	assert first.get('EVENT_DAY')!.str() == '2024-02-29'
	assert first.get('OFFSET_CLOCK')!.str() == '16:42:31.000007-0030'
	assert first.get('LOCAL_TS')!.str() == '2024-02-29T00:02:03.0098'
	assert first.get('OBSERVED')!.str() == '2024-03-01T00:15:00.000009+0100'
	second := result.next() or { panic('missing native row') }
	assert second.get_int('ID')! == 2
	assert second.get('OBSERVED')!.str() == '2024-02-29T23:15:00.000009+0000'
	assert result.next() == none
}
