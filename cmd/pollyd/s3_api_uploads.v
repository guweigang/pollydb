module main

import encoding.utf8
import net.http
import net.s3
import storage
import time

struct S3ApiActiveUpload {
	key       string
	id        string
	initiated i64
}

fn s3_api_list_uploads(req http.Request, query map[string]string, bucket string, actor string, root string, remote ?storage.S3MountedRepository) http.Response {
	for key, value in query {
		if key !in ['uploads', 'prefix', 'delimiter', 'encoding-type', 'key-marker', 'upload-id-marker',
			'max-uploads'] || !utf8.validate_str(value)
			|| value.bytes().any(it < 32 || it == 127) {
			return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid multipart listing query')
		}
	}
	max_uploads := s3_api_unsigned(query['max-uploads'] or { '1000' }) or {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid max-uploads')
	}
	encoding := query['encoding-type']
	if max_uploads < 1 || max_uploads > 1000 || encoding !in ['', 'url'] {
		return s3_api_error(req, .bad_request, 'InvalidArgument', 'Invalid multipart listing limits')
	}
	mut repository := storage.S3MultipartRepository.new(root, remote)
	active := repository.active_uploads(actor) or { return s3_api_multipart_error(req, err) }
	prefix := query['prefix']
	delimiter := query['delimiter']
	key_marker := query['key-marker']
	id_marker := if key_marker == '' { '' } else { query['upload-id-marker'] }
	encode := encoding == 'url'
	mut uploads := []S3ApiActiveUpload{cap: active.len}
	for upload in active {
		key := 'branches/${s3.uri_encode_query(upload.branch)}/${upload.key}'
		if key.starts_with(prefix) {
			uploads << S3ApiActiveUpload{key, upload.id, upload.initiated}
		}
	}
	uploads.sort_with_compare(fn (a &S3ApiActiveUpload, b &S3ApiActiveUpload) int {
		if a.key < b.key || (a.key == b.key && a.id < b.id) { return -1 }
		if a.key == b.key && a.id == b.id { return 0 }
		return 1
	})
	mut entries := []string{}
	mut last_key := ''
	mut last_id := ''
	mut truncated := false
	for upload in uploads {
		mut common := ''
		if delimiter != '' {
			remainder := upload.key[prefix.len..]
			if pos := remainder.index(delimiter) {
				common = upload.key[..prefix.len + pos + delimiter.len]
			}
		}
		key := if common != '' { common } else { upload.key }
		if key < key_marker || (key == key_marker && (common != '' || id_marker == '' || upload.id <= id_marker))
			|| (common != '' && common == last_key && last_id == '') {
			continue
		}
		if entries.len == int(max_uploads) {
			truncated = true
			break
		}
		last_key = key
		field := s3_api_list_field(key, encode)
		if common != '' {
			last_id = ''
			entries << '<CommonPrefixes><Prefix>${field}</Prefix></CommonPrefixes>'
		} else {
			last_id = upload.id
			date := if upload.initiated > 0 {
				'<Initiated>${time.unix(upload.initiated).format_rfc3339()}</Initiated>'
			} else {
				''
			}
			entries << '<Upload><Key>${field}</Key><UploadId>${upload.id}</UploadId><StorageClass>STANDARD</StorageClass>${date}</Upload>'
		}
	}
	mut body := '<ListMultipartUploadsResult xmlns="${s3_api_xml_ns}"><Bucket>${s3_api_escape(bucket)}</Bucket>'
	body += '<KeyMarker>${s3_api_list_field(key_marker, encode)}</KeyMarker><UploadIdMarker>${s3_api_escape(id_marker)}</UploadIdMarker>'
	body += '<Prefix>${s3_api_list_field(prefix, encode)}</Prefix><Delimiter>${s3_api_list_field(delimiter, encode)}</Delimiter>'
	if encode {
		body += '<EncodingType>url</EncodingType>'
	}
	if truncated {
		body += '<NextKeyMarker>${s3_api_list_field(last_key, encode)}</NextKeyMarker><NextUploadIdMarker>${last_id}</NextUploadIdMarker>'
	}
	body += '<MaxUploads>${max_uploads}</MaxUploads><IsTruncated>${truncated}</IsTruncated>' + entries.join('') + '</ListMultipartUploadsResult>'
	return s3_api_xml(.ok, body)
}
