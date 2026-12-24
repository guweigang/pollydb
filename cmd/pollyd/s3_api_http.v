module main

import crypto.md5
import crypto.sha1
import crypto.sha256
import encoding.base64
import encoding.binary
import encoding.hex
import hash.crc32
import io
import net
import net.http
import os
import rand
import runtime
import storage
import time

struct S3ApiTransfer {
mut:
	download ?storage.S3EndpointReadPlan
}

struct S3ApiPayload {
	path      string
	size      int
	sha256    string
	md5       string
	checksums map[string]string
}

fn s3_api_worker_count() int {
	cpus := runtime.nr_cpus()
	default_workers := if cpus <= 2 { 2 } else if cpus >= 4 { 4 } else { cpus }
	return env_int_bounded('POLLYD_S3_WORKERS', default_workers, 1, 32)
}

fn (api S3ApiHandler) serve(listener net.TcpListener) {
	mut socket := listener
	// Keep request spools and block buffers bounded even when clients are slow.
	worker_count := s3_api_worker_count()
	connections := chan &net.TcpConn{cap: 16}
	for _ in 0 .. worker_count {
		spawn api.serve_connections(connections)
	}
	for {
		conn := socket.accept() or { break }
		connections <- conn
	}
	connections.close()
}

fn (api S3ApiHandler) serve_connections(connections chan &net.TcpConn) {
	for {
		mut conn := <-connections or { return }
		api.serve_connection(mut conn)
	}
}

fn (api S3ApiHandler) serve_connection(mut conn net.TcpConn) {
	defer { conn.close() or {} }
	conn.set_read_timeout(30 * time.second)
	conn.set_write_timeout(30 * time.second)
	mut reader := io.new_buffered_reader(reader: conn, cap: 64 * 1024)
	defer { reader.free() }
	mut req := http.parse_request_head_with_timeout(mut reader, mut conn, 15 * time.second) or {
		s3_api_send(mut conn, http.new_response(status: .bad_request), none)
		return
	}
	length := s3_api_body_size(req) or {
		s3_api_send(mut conn, s3_api_error(req, .bad_request, 'InvalidRequest', 'Invalid HTTP body framing'), none)
		return
	}
	query := s3_api_query(if req.url.contains('?') { req.url.all_after('?') } else { '' }) or {
		s3_api_send(mut conn, s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid query parameters'), none)
		return
	}
	mut operation_query := query.clone()
	if 'X-Amz-Algorithm' in query {
		for field in s3_presign_fields {
			operation_query.delete(field)
		}
	}
	// Route metadata is signed. Strip it only from the local framing
	// copy so the part streams to disk before authentication.
	if req.url.all_before('?') == '/studio/_parts' {
		operation_query.delete('polly-db')
	}
	stream_part := s3_api_multipart_operation(req.method, operation_query) == .upload
	max_size := if stream_part {
		storage.s3_multipart_max_part_size
	} else {
		http.default_max_http1_request_body_size
	}
	if length > u64(max_size) {
		s3_api_send(mut conn, s3_api_error(req, .request_entity_too_large, 'EntityTooLarge', 'Request exceeds the upload limit'), none)
		return
	}
	if stream_part {
		// Check the signature before accepting a large body. Dispatch verifies it
		// again with the digest computed from the actual bytes on disk.
		api.authenticate(req, query, s3_api_header(req, 'X-Amz-Content-Sha256')) or {
			s3_api_send(mut conn, s3_api_error(req, .forbidden, 'SignatureDoesNotMatch', 'Invalid request signature'), none)
			return
		}
	}
	if s3_api_header(req, 'Expect').to_lower() == '100-continue' && length > 0 {
		conn.write_string('HTTP/1.1 100 Continue\r\n\r\n') or { return }
	}
	conn.set_read_deadline(time.now().add(5 * time.minute))
	mut payload := S3ApiPayload{}
	mut directory := ''
	defer {
		if directory != '' {
			os.rmdir_all(directory) or {}
		}
	}
	if stream_part {
		directory = os.join_path(os.temp_dir(), 'polly-s3-part-' + rand.uuid_v4())
		os.mkdir(directory, mode: 0o700) or {
			directory = ''
			s3_api_send(mut conn, s3_api_error(req, .internal_server_error, 'InternalError', 'Cannot stage upload'), none)
			return
		}
		payload = s3_api_spool_part(mut reader, os.join_path(directory, 'part'), int(length)) or {
			s3_api_send(mut conn, s3_api_error(req, .bad_request, 'IncompleteBody', 'Could not read the complete upload part'), none)
			return
		}
	} else if length > 0 {
		mut data := []u8{len: int(length)}
		io.read_exact(mut reader, mut data) or {
			s3_api_send(mut conn, s3_api_error(req, .bad_request, 'IncompleteBody', 'Could not read the complete request'), none)
			return
		}
		req.data = data.bytestr()
	}
	mut transfer := S3ApiTransfer{}
	response := api.handle(req, payload, mut transfer)
	s3_api_send(mut conn, response, transfer.download)
}

fn s3_api_body_size(req http.Request) !u64 {
	if req.header.contains(.transfer_encoding) {
		return error('transfer encoding requires a separate S3 streaming signature protocol')
	}
	values := req.header.values(.content_length)
	if values.len == 0 {
		return 0
	}
	length := s3_api_unsigned(values[0].trim_space())!
	for value in values[1..] {
		if s3_api_unsigned(value.trim_space())! != length {
			return error('conflicting Content-Length values')
		}
	}
	return length
}

fn s3_api_send(mut conn net.TcpConn, response http.Response, download ?storage.S3EndpointReadPlan) {
	mut reply := response
	reply.header.set(.connection, 'close')
	if !reply.header.contains(.content_length) {
		reply.header.set(.content_length, reply.body.len.str())
	}
	conn.write(reply.bytes()) or { return }
	if plan := download {
		plan.write_to(mut conn) or { return }
	}
}

fn s3_api_spool_part(mut reader io.Reader, path string, size int) !S3ApiPayload {
	mut file := os.open_file(path, 'wb', 0o600)!
	defer { file.close() }
	mut sha := sha256.new()
	mut md := md5.new()
	mut sha_one := sha1.new()
	crc := crc32.new(crc32.ieee)
	crc_c := crc32.new(crc32.castagnoli)
	mut checksum := u32(0)
	mut checksum_c := u32(0)
	mut buffer := []u8{len: 256 * 1024}
	mut remaining := size
	for remaining > 0 {
		length := if remaining < buffer.len { remaining } else { buffer.len }
		mut chunk := buffer[..length]
		io.read_exact(mut reader, mut chunk)!
		if file.write(chunk)! != length {
			return error('short write to upload spool')
		}
		sha.write(chunk)!
		md.write(chunk)!
		sha_one.write(chunk)!
		checksum = crc.update(checksum, chunk)
		checksum_c = crc_c.update(checksum_c, chunk)
		remaining -= length
	}
	sha_bytes := sha.sum([])
	return S3ApiPayload{
		path:      path
		size:      size
		md5:       md.sum([]).hex()
		sha256:    sha_bytes.hex()
		checksums: {
			'x-amz-checksum-sha1':   base64.encode(sha_one.sum([]))
			'x-amz-checksum-sha256': base64.encode(sha_bytes)
			'x-amz-checksum-crc32':  s3_api_crc_checksum(checksum)
			'x-amz-checksum-crc32c': s3_api_crc_checksum(checksum_c)
		}
	}
}

fn s3_api_crc_checksum(value u32) string {
	mut bytes := []u8{len: 4}
	binary.big_endian_put_u32(mut bytes, value)
	return base64.encode(bytes)
}

fn s3_api_spool_checksums(req http.Request, payload S3ApiPayload) !map[string]string {
	if value := req.header.get_custom('Content-MD5') {
		if value != base64.encode(hex.decode(payload.md5)!) {
			return error('invalid Content-MD5')
		}
	}
	mut checked := map[string]string{}
	for key in req.header.keys() {
		name := key.to_lower()
		if name.starts_with('x-amz-checksum-') {
			values := req.header.custom_values(name)
			if name !in payload.checksums || values.len != 1 || values[0] != payload.checksums[name] {
				return error('invalid part checksum')
			}
			checked[name] = values[0]
		}
	}
	algorithm := s3_api_header(req, 'X-Amz-Sdk-Checksum-Algorithm')
	if algorithm != '' && 'x-amz-checksum-' + algorithm.to_lower() !in checked {
		return error('declared checksum missing')
	}
	return checked
}
