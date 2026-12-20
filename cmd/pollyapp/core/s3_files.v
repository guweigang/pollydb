module core

import net.s3
import os

pub struct S3ObjectItem {
pub:
	full_key      string
	display_key   string
	size          i64
	size_label    string
	last_modified string
	etag          string
}

pub fn format_byte_size(bytes i64) string {
	if bytes < 0 {
		return '0 B'
	}
	if bytes < 1024 {
		return '${bytes} B'
	}
	kb := f64(bytes) / 1024.0
	if kb < 1024.0 {
		return '${kb:.1f} KB'
	}
	mb := kb / 1024.0
	if mb < 1024.0 {
		return '${mb:.1f} MB'
	}
	gb := mb / 1024.0
	return '${gb:.2f} GB'
}

pub fn s3_branch_stem(branch string) string {
	b := if branch.trim_space() != '' { branch.trim_space() } else { 'main' }
	return 'branches/${b}/'
}

pub fn s3_branch_prefix(branch string, filter_prefix string) string {
	stem := s3_branch_stem(branch)
	clean_filter := filter_prefix.trim_space().trim_left('/')
	return stem + clean_filter
}

pub fn strip_branch_stem(full_key string, branch string) string {
	stem := s3_branch_stem(branch)
	if full_key.starts_with(stem) {
		return full_key[stem.len..]
	}
	return full_key
}

pub fn new_instance_s3_client(inst InstanceConfig, bucket string) !s3.Client {
	if !inst.s3_api_enabled {
		return error('当前实例未开启 S3 兼容接口，请在 Server Settings 中启用')
	}
	if inst.s3_api_addr.trim_space() == '' {
		return error('S3 监听地址为空')
	}
	if inst.s3_api_access_key.trim_space() == '' || inst.s3_api_secret_key.trim_space() == '' {
		return error('S3 Access Key 或 Secret Key 为空')
	}
	b := bucket.trim_space()
	if b == '' {
		return error('未选择有效的数据库 (Bucket)')
	}
	endpoint := if inst.s3_api_addr.starts_with('http://') || inst.s3_api_addr.starts_with('https://') {
		inst.s3_api_addr.trim_space()
	} else {
		'http://${inst.s3_api_addr.trim_space()}'
	}
	region := if inst.s3_api_region.trim_space() != '' {
		inst.s3_api_region.trim_space()
	} else {
		'us-east-1'
	}
	return s3.new_client(s3.Credentials{
		access_key_id:     inst.s3_api_access_key.trim_space()
		secret_access_key: inst.s3_api_secret_key.trim_space()
		region:            region
		bucket:            b
		endpoint:          endpoint
		insecure_http:     endpoint.starts_with('http://')
	})
}

pub fn list_s3_files(inst InstanceConfig, bucket string, branch string, filter_prefix string) ![]S3ObjectItem {
	client := new_instance_s3_client(inst, bucket)!
	prefix := s3_branch_prefix(branch, filter_prefix)
	res := client.list(s3.ListOptions{
		prefix:   prefix
		max_keys: 200
	})!
	mut items := []S3ObjectItem{cap: res.objects.len}
	for obj in res.objects {
		items << S3ObjectItem{
			full_key:      obj.key
			display_key:   strip_branch_stem(obj.key, branch)
			size:          obj.size
			size_label:    format_byte_size(obj.size)
			last_modified: format_s3_timestamp(obj.last_modified)
			etag:          obj.etag.trim('"')
		}
	}
	return items
}

pub fn upload_s3_file(inst InstanceConfig, bucket string, branch string, target_prefix string, local_path string) !string {
	if !os.is_file(local_path) {
		return error('本地文件不存在: ${local_path}')
	}
	client := new_instance_s3_client(inst, bucket)!
	file_name := os.file_name(local_path)
	mut rel := target_prefix.trim_space().trim_left('/')
	if rel != '' && !rel.ends_with('/') {
		rel += '/'
	}
	full_key := s3_branch_stem(branch) + rel + file_name
	client.upload_file(full_key, local_path, s3.PutOptions{ hash_payload: true })!
	return full_key
}

pub fn download_s3_file(inst InstanceConfig, bucket string, full_key string, dest_path string) ! {
	client := new_instance_s3_client(inst, bucket)!
	data := client.get(full_key, s3.GetOptions{})!
	dir := os.dir(dest_path)
	if dir != '' {
		os.mkdir_all(dir)!
	}
	os.write_file_array(dest_path, data)!
}

pub fn delete_s3_file(inst InstanceConfig, bucket string, full_key string) ! {
	client := new_instance_s3_client(inst, bucket)!
	client.delete(full_key, s3.StatOptions{})!
}

fn format_s3_timestamp(raw string) string {
	trimmed := raw.trim_space()
	if trimmed.len >= 19 && trimmed.contains('T') {
		return trimmed[..10] + ' ' + trimmed[11..19]
	}
	return if trimmed != '' { trimmed } else { '-' }
}
