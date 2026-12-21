module main

import db.pg
import encoding.base64
import io
import json2
import net.unix
import os
import sync
import time

// The bridge runs next to vhttpd. Never share its socket outside the owning
// account, or hand a PostgreSQL handle back to another request on error.
struct ReadPools {
mut:
	mu      &sync.Mutex = sync.new_mutex()
	handles map[string]&pg.DB
	last    map[string]i64
}

fn (mut pools ReadPools) acquire(name string, key string) !&pg.DB {
	pools.mu.lock()
	defer { pools.mu.unlock() }
	if existing := pools.handles[key] {
		pools.last[key] = time.now().unix()
		return existing
	}
	if pools.handles.len >= 4 {
		for id, mut old in pools.handles {
			if old.stats().in_use == 0 {
				pools.handles.delete(id)
				pools.last.delete(id)
				old.close()!
				break
			}
		}
		if pools.handles.len >= 4 { return error('busy') }
	}
	db := pg.connect(config(name)!,
		max_open_conns:    3
		max_idle_conns:    2
		conn_max_lifetime: 120 * time.second
	)!
	pools.handles[key] = db
	pools.last[key] = time.now().unix()
	return db
}

fn (mut pools ReadPools) discard(key string, mut db pg.DB) {
	pools.mu.lock()
	defer { pools.mu.unlock() }
	if current := pools.handles[key] {
		if voidptr(current) == voidptr(&db) {
			pools.handles.delete(key)
			pools.last.delete(key)
		}
	}
	db.close() or {}
}

fn serve_read(mut socket unix.StreamConn, mut pools ReadPools) ! {
	socket.set_read_timeout(16 * time.second)
	socket.set_write_timeout(16 * time.second)
	mut input := io.new_buffered_reader(reader: socket)
	fields := input.read_line(max_len: 256)!.split(' ')
	if fields.len != 3 { return error('invalid lease') }
	name, oid, branch := fields[0], fields[1], fields[2]
	if name.len !in 1 .. 64 || branch.len !in 1 .. 101 || oid == ''
		|| !oid.bytes().all(it.is_digit()) || !name.bytes().all(it.is_alnum() || it in [
		`_`,
		`.`,
		`-`,
	])
		|| !branch.bytes().all(it.is_alnum() || it in [`_`, `.`, `/`, `-`]) {
		return error('invalid lease')
	}
	key := name + ':' + oid
	mut db := pools.acquire(name, key)!
	mut conn := db.conn()!
	mut clean := false
	defer {
		if !clean { pools.discard(key, mut db) }
		conn.close() or {}
	}
	conn.exec('SWITCH BRANCH "' + branch + '"')!
	// PollyDB pins one snapshot at BEGIN. Declare read-only up front so
	// the server can open the published revision without checkpointing.
	conn.exec('BEGIN READ ONLY')!
	socket.write_string('ready\n')!
	for {
		line := input.read_line(max_len: 4194304)!
		req := json2.decode[Request](line)!
		done := req.sql in ['COMMIT', 'ROLLBACK']
		if !done && !req.sql.trim_space().to_upper().starts_with('SELECT ') {
			return error('read only')
		}
		result := query(mut conn, line) or { Response{ error: err.msg() } }
		clean = done && result.ok
		socket.write_string(base64.encode_str(json2.encode(result,
			escape_unicode: true
			time_as_unix:   true
		)) + '\n')!
		if done || !result.ok { return }
	}
}

fn pool_worker(mut socket unix.StreamConn, mut pools ReadPools, active chan bool) {
	defer {
		socket.close() or {}
		_ := <-active
	}
	serve_read(mut socket, mut pools) or {}
}

fn watch_parent(parent int, path string, mut pools ReadPools) {
	for os.getppid() == parent && parent > 1 {
		time.sleep(time.second)
		pools.mu.lock()
		for id in pools.last.keys() {
			if time.now().unix() - pools.last[id] < 60 { continue }
			mut db := pools.handles[id] or { continue }
			if db.stats().in_use != 0 { continue }
			pools.handles.delete(id)
			pools.last.delete(id)
			db.close() or {}
		}
		pools.mu.unlock()
	}
	os.rm(path) or {}
	if os.base(os.dir(path)).starts_with('polly-pg.') { os.rmdir(os.dir(path)) or {} }
	exit(0)
}

fn serve_pool() ! {
	path := os.getenv('STUDIO_PG_SOCKET')
	dir := os.stat(os.dir(path))!
	if !path.starts_with('/') || dir.uid != u32(os.getuid()) || dir.mode & 0o077 != 0 || os.exists(path) {
		return error('use a new socket in a private directory')
	}
	os.signal_ignore(.pipe)
	mut listener := unix.listen_stream(path)!
	defer { listener.close() or {} }
	mut pools := &ReadPools{}
	spawn watch_parent(os.getppid(), path, mut pools)
	active := chan bool{cap: 8}
	for {
		mut socket := listener.accept()!
		active <- true
		spawn pool_worker(mut socket, mut pools, active)
	}
}

fn relay_read() ! {
	mut socket := unix.connect_stream(os.getenv('STUDIO_PG_SOCKET'))!
	defer { socket.close() or {} }
	socket.write_string(os.args[2..].join(' ') + '\n')!
	mut reader := io.new_buffered_reader(reader: socket)
	for {
		line := reader.read_line(max_len: 67108864)!
		println(line)
		flush_stdout()
		if line == 'ready' && !first_input_ready() { return }
		message := os.get_raw_line()
		if message.trim_space() == '' { return }
		socket.write_string(message.trim_right('\r\n') + '\n')!
	}
}
