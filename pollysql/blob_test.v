module pollysql

import crypto.md5
import os
import storage
import time
import vsql

fn blob_at(mut conn vsql.Connection, id int) !vsql.Value {
	mut rows := conn.query('SELECT payload FROM assets WHERE id=${id}')!
	row := rows.next() or { return error('missing BLOB row') }
	return row.get('PAYLOAD')
}

fn test_sql_blob_roundtrip() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-blob-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut conn := open(root, 'main', 'main')!
	conn.query('CREATE TABLE assets (id INTEGER PRIMARY KEY, payload BLOB)')!
	conn.query("INSERT INTO assets VALUES (1, '00Ff80'), (2, ''), (3, NULL)")!
	assert blob_at(mut conn, 1)!.blob_bytes()! == [u8(0), 255, 128]
	assert blob_at(mut conn, 2)!.blob_bytes()!.len == 0
	assert blob_at(mut conn, 3)!.is_null
	conn.query("INSERT INTO assets VALUES (4, X'00FF80')")!
	mut rows := conn.query("SELECT OCTET_LENGTH(payload) AS n FROM assets WHERE payload=X'00ff80'")!
	for _ in 0 .. 2 {
		assert (rows.next() or { return error('missing matching BLOB') }).get_int('N')! == 3
	}
	assert rows.next() == none
	conn.query('DELETE FROM assets WHERE id=4')!
	mut parts := conn.query('SELECT POLLY_BLOB_HEX(payload, CAST(1 AS INTEGER), CAST(2 AS INTEGER)) AS part, POLLY_BLOB_SHA256(payload) AS digest FROM assets WHERE id=1')!
	part := parts.next() or { return error('missing slice') }
	assert part.get_string('PART')! == 'ff80'
	assert part.get_string('DIGEST')!.len == 64
	conn.query('CREATE BRANCH review FROM main')!
	mut stmt := conn.prepare('UPDATE assets SET payload=:data WHERE id=1')!
	stmt.query({
		'DATA': vsql.new_blob_value([u8(12), 0])
	})!
	conn.query('BEGIN')!
	conn.query("UPDATE assets SET payload='ab' WHERE id=1")!
	conn.query('ROLLBACK')!
	conn.close()
	mut reopened := open(root, 'main', 'main')!
	defer { reopened.close() }
	assert blob_at(mut reopened, 1)!.blob_bytes()! == [u8(12), 0]
	mut review := open(root, 'main', 'review')!
	defer { review.close() }
	assert blob_at(mut review, 1)!.blob_bytes()! == [u8(0), 255, 128]
	for bad in ['abc', 'zz'] {
		reopened.query("INSERT INTO assets VALUES (5, '${bad}')") or {
			assert err.msg().contains('hexadecimal')
			continue
		}
		return error('invalid hex accepted')
	}
}

fn test_staged_blob_upload() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-stage-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut conn := open(root, 'main', 'main')!
	defer { conn.close() }
	conn.query('CREATE TABLE uploads (id INTEGER PRIMARY KEY, payload BLOB)')!
	mut repo := storage.S3MultipartRepository.new(root, none)
	target := storage.S3MultipartTarget{'main', 'test.bin', 'tester'}
	id := repo.create(target, 'application/octet-stream', 3600)!
	first := []u8{len: 5242880, init: 42}
	mut parts := []storage.S3MultipartSelection{}
	for i, data in [first, [u8(0), 255]] {
		path := os.join_path(root, 'part')
		os.write_file_array(path, data)!
		tag := repo.upload_file(id, target, i + 1, path, data.len, md5.sum(data).hex())!
		parts << storage.S3MultipartSelection{i + 1, tag}
	}
	finish := storage.S3MultipartComplete{ parts: parts }
	mut receipt := repo.poll_blob(id, target, finish)!
	assert receipt.ticket == ''
	for _ in 0 .. 500 {
		time.sleep(20 * time.millisecond)
		receipt = repo.poll_blob(id, target, finish)!
		if receipt.ticket != '' { break }
	}
	assert receipt.ticket.len == 96
	assert receipt == repo.seal_blob(id, target, finish)!
	assert receipt.size == first.len + 2
	store := storage.BlobStore.new(root)
	if _ := store.bind_upload('review', receipt.ticket) {
		assert false
	}
	if _ := store.bind_upload('main', id + '0'.repeat(64)) {
		assert false
	}
	sql := "INSERT INTO uploads VALUES (1,POLLY_BLOB_UPLOAD(CAST('${receipt.ticket}' AS VARCHAR(96))))"
	conn.query('BEGIN')!
	conn.query(sql)!
	conn.query('ROLLBACK')!
	conn.query(sql)!
	mut result := conn.query('SELECT OCTET_LENGTH(payload) AS n, POLLY_BLOB_HEX(payload,CAST(5242879 AS INTEGER),CAST(3 AS INTEGER)) AS part, POLLY_BLOB_SHA256(payload) AS h FROM uploads')!
	row := result.next() or { return error('missing row') }
	assert row.get_int('N')! == receipt.size
	assert row.get_string('PART')! == '2a00ff'
	assert row.get_string('H')! == receipt.checksum
}

// Exercise the SQL parser and builtins without allocating a multi-GiB buffer.
fn test_blob_bigint_length_and_offset() ! {
	root := os.join_path(os.temp_dir(), 'pollysql-big-blob-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := storage.PersistentDatabase.init(root, 'main')!
	db.close()!
	mut conn := open(root, 'main', 'main')!
	defer { conn.close() }
	conn.register_function('LARGE_PAYLOAD(INTEGER) BLOB', fn (args []vsql.Value) !vsql.Value {
		return vsql.deferred_blob(vsql.BlobSource{
			size: i64(5) << 30
			read: fn (start i64, end i64) ![]u8 {
				if start != 5368709119 || end != 5368709120 { return error('incorrect BLOB range') }
				return [u8(255)]
			}
		})
	})!
	payload := 'LARGE_PAYLOAD(CAST(1 AS INTEGER))'
	mut result := conn.query('SELECT OCTET_LENGTH(${payload}) AS n, POLLY_BLOB_HEX(${payload}, CAST(5368709119 AS BIGINT), CAST(131072 AS INTEGER)) AS tail')!
	row := result.next() or { return error('missing large BLOB result') }
	assert row.get('N')!.int_value() == 5368709120
	assert row.get_string('TAIL')! == 'ff'
}
