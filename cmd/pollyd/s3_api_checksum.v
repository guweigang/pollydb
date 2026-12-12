module main

import crypto.md5
import crypto.sha1
import crypto.sha256
import encoding.base64
import encoding.binary
import hash.crc32
import net.http

fn s3_api_validate_put_checksums(req http.Request, data []u8) !map[string]string {
	if md5_value := req.header.get_custom('Content-MD5') {
		if md5_value != base64.encode(md5.sum(data)) {
			return error('invalid Content-MD5')
		}
	}
	mut checksums := map[string]string{}
	for key in req.header.keys() {
		name := key.to_lower()
		if !name.starts_with('x-amz-checksum-') {
			continue
		}
		values := req.header.custom_values(name)
		if values.len != 1 {
			return error('invalid checksum header')
		}
		expected := match name {
			'x-amz-checksum-sha1' { sha1.sum(data) }
			'x-amz-checksum-sha256' { sha256.sum(data) }
			'x-amz-checksum-crc32', 'x-amz-checksum-crc32c' {
				value := if name.ends_with('crc32c') {
					crc32.sum_crc32c(data)
				} else {
					crc32.sum(data)
				}
				mut bytes := []u8{len: 4}
				binary.big_endian_put_u32(mut bytes, value)
				bytes
			}
			else { return error('unsupported checksum') }
		}
		if values[0] != base64.encode(expected) {
			return error('invalid checksum')
		}
		checksums[name] = values[0]
	}
	algorithm := s3_api_header(req, 'X-Amz-Sdk-Checksum-Algorithm')
	if algorithm != '' && 'x-amz-checksum-' + algorithm.to_lower() !in checksums {
		return error('declared checksum missing')
	}
	return checksums
}
