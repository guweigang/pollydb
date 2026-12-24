module main

import encoding.base64
import net.unix
import os
import time

const max_native_frame = 16 * 1024 * 1024

fn read_native_frame(mut socket unix.StreamConn, size int) ![]u8 {
	mut data := []u8{len: size}
	mut offset := 0
	for offset < size {
		count := socket.read(mut data[offset..])!
		if count <= 0 {
			return error('incomplete vhttpd frame')
		}
		offset += count
	}
	return data
}

fn native_exchange(path string, request string) !string {
	mut socket := unix.connect_stream(path)!
	defer { socket.close() or {} }
	socket.set_read_timeout(4 * time.second)
	socket.set_write_timeout(4 * time.second)
	size := request.len
	if size < 1 || size > max_native_frame {
		return error('invalid vhttpd request size')
	}
	header := [u8(size >> 24), u8(size >> 16), u8(size >> 8), u8(size)]
	socket.write_ptr(&header[0], header.len)!
	socket.write_string(request)!
	reply := read_native_frame(mut socket, 4)!
	length := (u32(reply[0]) << 24) | (u32(reply[1]) << 16) | (u32(reply[2]) << 8) | u32(reply[3])
	if length < 1 || length > max_native_frame {
		return error('invalid vhttpd response size')
	}
	return read_native_frame(mut socket, int(length))!.bytestr()
}

// Forward the vhttpd socket protocol over the existing vjsx child-process
// channel. The cache and the database pool stay inside vhttpd.
fn run_native_exchange(path string) ! {
	if !path.starts_with('/') {
		return error('missing vhttpd socket path')
	}
	println('ready')
	flush_stdout()
	if !first_input_ready() { return }
	for {
		message := os.get_raw_line()
		if message.trim_space() == '' { return }
		result := native_exchange(path, message)!
		println(base64.encode_str(result))
		flush_stdout()
	}
}
