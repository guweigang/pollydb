module pollysql

import crypto.sha256
import vsql
import storage

fn stored_blob(store storage.BlobStore, ref storage.BlobRef) !vsql.Value {
	checksum := store.checksum(ref)!
	return vsql.deferred_blob(vsql.BlobSource{
		ref:      ref.encode()!.hex()
		checksum: checksum
		size:     ref.size
		read:     fn [store, ref] (start i64, end i64) ![]u8 {
			return store.read_range(ref, start, end)
		}
	})
}

fn sql_blob_hex(args []vsql.Value) !vsql.Value {
	if args.any(it.is_null) {
		return vsql.new_null_value(.is_varchar)
	}
	start := args[1].int_value()
	length := args[2].int_value()
	if start < 0 || length < 0 || length > 131072 {
		return error_with_code('invalid BLOB range', vsql.sqlstate_to_int('22023'))
	}
	size := args[0].blob_size()
	if start >= size {
		return vsql.new_varchar_value('')
	}
	end := if start + length < size { start + length } else { size }
	return vsql.new_varchar_value(args[0].blob_range(start, end)!.hex())
}

fn sql_blob_sha256(args []vsql.Value) !vsql.Value {
	if args[0].is_null {
		return vsql.new_null_value(.is_varchar)
	}
	if source := args[0].blob_source {
		if source.checksum != '' { return vsql.new_varchar_value(source.checksum) }
	}
	return vsql.new_varchar_value(sha256.sum(args[0].blob_bytes()!).hex())
}
