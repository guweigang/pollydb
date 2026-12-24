// Studio PostgreSQL bridge. Writes always use a dedicated connection.
module main

import db.pg
import os
import time
import json2
import encoding.base64

struct Request {
	sql    string
	params []string
}

struct Response {
	ok      bool
	columns []string
	rows    []map[string]string
	error   string
}

fn query(mut conn pg.Conn, message string) !Response {
	req := json2.decode[Request](message)!
	result := if req.params.len == 0 {
		conn.exec_result(req.sql)!
	} else {
		conn.exec_param_many_result(req.sql, req.params)!
	}
	mut rows := []map[string]string{cap: result.rows.len}
	for row in result.rows {
		mut item := map[string]string{}
		for i, name in result.names {
			item[name] = row.val(i)
		}
		rows << item
	}
	return Response{ ok: true, columns: result.names, rows: rows }
}

// The Workbench vjsx child_process host waits synchronously after five
// idle polls. Keep its pipe active while the transaction awaits JS.
// Bound the lifetime even if the parent disappears mid-transaction.
fn watch() {
	for _ in 0 .. 2800 {
		eprint('.')
		time.sleep(5 * time.millisecond)
	}
	exit(1)
}

fn config(database string) !pg.Config {
	host := os.getenv('STUDIO_AUTH_PGHOST')
	port := os.getenv('STUDIO_AUTH_PGPORT').int()
	user := os.getenv('STUDIO_DB_USER')
	if host == '' || port < 1 || port > 65535 || user == '' || os.getenv('PGPASSFILE') == '' {
		return error('missing Studio PostgreSQL connection settings')
	}
	return pg.Config{
		host:     host
		port:     port
		user:     user
		dbname:   database
	}
}

fn main() {
	$if !windows {
		if os.args.len == 3 && os.args[1] == '--vhttpd-wire' {
			spawn watch()
			run_native_exchange(os.args[2]) or { exit(1) }
			return
		}

	}
	spawn watch()
	if os.args.len != 2 { exit(1) }
	cfg := config(os.args[1]) or { exit(1) }
	mut conn := pg.connect_direct(cfg) or { exit(1) }
	defer { conn.close() or {} }
	// Complete a handshake before accepting SQL. An idle parent must
	// release this connection, even during cold startup of the host.
	println('ready')
	flush_stdout()
	if !first_input_ready() { return }
	for {
		line := os.get_raw_line()
		if line.trim_space() == '' { break }
		response := query(mut conn, line) or { Response{ error: err.msg() } }
		println(base64.encode_str(json2.encode(response, escape_unicode: true, time_as_unix: true)))
		flush_stdout()
	}
}

// Both bridge modes need a bounded handshake if vjsx stops polling the pipe.
fn first_input_ready() bool {
	for _ in 0 .. 200 {
		if os.fd_is_pending(0) { return true }
		time.sleep(5 * time.millisecond)
	}
	return false
}
