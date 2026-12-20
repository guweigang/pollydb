module core

import os
import rand
import time
import x.json2

pub const default_pg_port = 5432
pub const default_http_port = 19191
pub const default_s3_api_port = 19000
pub const config_version = 2

pub struct InstanceConfig {
pub mut:
	id                   string
	name                 string
	pg_port              int    = default_pg_port
	github_api_enabled   bool   = true
	http_addr            string = '127.0.0.1:19191'
	s3_api_enabled       bool
	s3_api_addr          string = '127.0.0.1:19000'
	s3_api_region        string = 'us-east-1'
	s3_api_access_key    string = 'polly'
	s3_api_secret_key    string
	s3_api_user          string
	blob_store_backend   string = 'local'
	blob_store_uri       string
	blob_store_endpoint  string
	blob_store_region    string = 'us-east-1'
	blob_store_cache_dir string
	meta_dir             string
	data_dir             string
	config_path          string
	trust_local          bool = true
	db_user              string
	auto_start           bool
	extra_env            map[string]string
}

pub struct AppConfig {
pub mut:
	version       int = config_version
	selected_id   string
	theme         string = 'system'
	sidebar_width f64    = 224.0
	update_url    string
	pollyd_path   string
	polly_path    string
	psql_path     string
	instances     []InstanceConfig
}

pub fn app_support_dir() string {
	base := os.config_dir() or { os.join_path(os.home_dir(), '.config') }
	return os.join_path(base, 'PollyTree')
}

pub fn default_config_path() string {
	return os.join_path(app_support_dir(), 'pollyapp.json')
}

pub fn default_meta_dir() string {
	override := os.getenv('POLLYTREE_META_DIR').trim_space()
	if override != '' {
		return os.abs_path(override)
	}
	return os.join_path(app_support_dir(), 'meta')
}

pub fn default_data_dir(instance_id string) string {
	return os.join_path(app_support_dir(), 'databases', instance_id)
}

pub fn default_logs_dir() string {
	return os.join_path(app_support_dir(), 'logs')
}

pub fn generate_s3_secret() string {
	return rand.uuid_v4().replace('-', '')
}

pub fn (inst InstanceConfig) effective_meta_dir() string {
	trimmed := inst.meta_dir.trim_space()
	if trimmed != '' {
		return os.abs_path(trimmed)
	}
	return default_meta_dir()
}

pub fn (inst InstanceConfig) effective_data_dir() string {
	trimmed := inst.data_dir.trim_space()
	if trimmed != '' {
		return os.abs_path(trimmed)
	}
	id := if inst.id != '' { inst.id } else { 'default' }
	return default_data_dir(id)
}

pub fn (inst InstanceConfig) effective_s3_user() string {
	if inst.s3_api_user.trim_space() != '' {
		return inst.s3_api_user.trim_space()
	}
	if inst.db_user.trim_space() != '' {
		return inst.db_user.trim_space()
	}
	return 'admin'
}

pub fn (inst InstanceConfig) effective_blob_store_backend() string {
	return if inst.blob_store_backend.trim_space() == 's3' { 's3' } else { 'local' }
}

pub fn (inst InstanceConfig) effective_blob_cache_dir() string {
	trimmed := inst.blob_store_cache_dir.trim_space()
	if trimmed != '' {
		return os.abs_path(expand_home(trimmed))
	}
	id := if inst.id != '' { inst.id } else { 'default' }
	return os.join_path(app_support_dir(), 'instances', id, 'blob_cache')
}

pub fn (inst InstanceConfig) effective_blob_store_display() string {
	if inst.effective_blob_store_backend() == 's3' {
		uri := inst.blob_store_uri.trim_space()
		ep := inst.blob_store_endpoint.trim_space()
		if ep != '' {
			return '${uri} (${ep})'
		}
		return if uri != '' { uri } else { 's3://(未配置)' }
	}
	return inst.effective_data_dir()
}

pub fn (inst InstanceConfig) managed_config_path() string {
	id := if inst.id != '' { inst.id } else { 'default' }
	return os.join_path(app_support_dir(), 'instances', id, 'pollyd.managed.toml')
}

pub fn default_app_config() AppConfig {
	pg_port := next_available_port([], default_pg_port)
	offset := if pg_port >= default_pg_port { pg_port - default_pg_port } else { 0 }
	default_inst := InstanceConfig{
		id:                 'default'
		name:               'PollyDB Local'
		pg_port:            pg_port
		github_api_enabled: true
		http_addr:          '127.0.0.1:${default_http_port + offset}'
		s3_api_enabled:     false
		s3_api_addr:        '127.0.0.1:${default_s3_api_port + offset}'
		s3_api_region:      'us-east-1'
		s3_api_access_key:  'polly'
		s3_api_secret_key:  generate_s3_secret()
		meta_dir:           default_meta_dir()
		data_dir:           default_data_dir('default')
		trust_local:        true
	}
	return AppConfig{
		version:     config_version
		selected_id: default_inst.id
		instances:   [default_inst]
	}
}

pub fn next_available_port(instances []InstanceConfig, base int) int {
	mut port := base
	for port < 65535 {
		mut used := false
		for inst in instances {
			if inst.pg_port == port {
				used = true
				break
			}
		}
		if !used && !probe_tcp_port(port) {
			return port
		}
		port++
	}
	return base
}

pub fn new_instance_template(instances []InstanceConfig) InstanceConfig {
	pg_port := next_available_port(instances, default_pg_port)
	offset := if pg_port >= default_pg_port { pg_port - default_pg_port } else { instances.len }
	http_port := default_http_port + offset
	s3_port := default_s3_api_port + offset
	idx := instances.len + 1
	id := 'inst_${time.now().unix()}_${idx}'
	return InstanceConfig{
		id:                 id
		name:               'PollyDB ${idx}'
		pg_port:            pg_port
		github_api_enabled: true
		http_addr:          '127.0.0.1:${http_port}'
		s3_api_enabled:     false
		s3_api_addr:        '127.0.0.1:${s3_port}'
		s3_api_region:      'us-east-1'
		s3_api_access_key:  'polly'
		s3_api_secret_key:  generate_s3_secret()
		meta_dir:           os.join_path(app_support_dir(), 'instances', id, 'meta')
		data_dir:           os.join_path(app_support_dir(), 'instances', id, 'databases')
		trust_local:        true
	}
}

pub fn load_config(path string) !AppConfig {
	if !os.is_file(path) {
		return default_app_config()
	}
	raw := os.read_file(path)!
	mut cfg := json2.decode[AppConfig](raw)!
	if cfg.instances.len == 0 {
		return default_app_config()
	}
	migrating_v1 := cfg.version < 2
	cfg.version = config_version
	if cfg.theme !in ['system', 'light', 'dark'] {
		cfg.theme = 'system'
	}
	if cfg.sidebar_width < 150.0 || cfg.sidebar_width > 480.0 {
		cfg.sidebar_width = 224.0
	}
	mut has_selected := false
	for mut inst in cfg.instances {
		if inst.id == '' {
			inst.id = 'inst_${time.now().unix()}'
		}
		if inst.name == '' {
			inst.name = 'PollyDB'
		}
		if inst.pg_port <= 0 || inst.pg_port > 65535 {
			inst.pg_port = default_pg_port
		}
		if inst.http_addr.trim_space() == '' {
			inst.http_addr = '127.0.0.1:${default_http_port}'
		}
		if migrating_v1 {
			inst.github_api_enabled = true
		}
		if inst.s3_api_addr.trim_space() == '' {
			inst.s3_api_addr = '127.0.0.1:${default_s3_api_port}'
		}
		if inst.s3_api_region.trim_space() == '' {
			inst.s3_api_region = 'us-east-1'
		}
		if inst.s3_api_access_key.trim_space() == '' {
			inst.s3_api_access_key = 'polly'
		}
		if inst.s3_api_secret_key.trim_space() == '' {
			inst.s3_api_secret_key = generate_s3_secret()
		}
		if inst.blob_store_backend !in ['local', 's3'] {
			inst.blob_store_backend = 'local'
		}
		if inst.blob_store_region.trim_space() == '' {
			inst.blob_store_region = 'us-east-1'
		}
		if inst.id == cfg.selected_id {
			has_selected = true
		}
	}
	if !has_selected {
		cfg.selected_id = cfg.instances[0].id
	}
	return cfg
}

pub fn save_config(path string, cfg AppConfig) ! {
	dir := os.dir(path)
	if dir != '' {
		os.mkdir_all(dir)!
	}
	encoded := json2.encode[AppConfig](cfg, prettify: true)
	os.write_file(path, encoded)!
}

pub fn validate_instance_config(inst InstanceConfig) ! {
	if inst.name.trim_space() == '' {
		return error('实例名称不能为空')
	}
	if inst.pg_port < 1 || inst.pg_port > 65535 {
		return error('PostgreSQL 端口必须在 1 ~ 65535 之间')
	}
	if inst.github_api_enabled && inst.http_addr.trim_space() == '' {
		return error('开启 GitHub RESTful 接口时必须填写监听地址')
	}
	if inst.s3_api_enabled {
		if inst.trust_local {
			return error('开启 S3 接口必须关闭本地免密模式，并使用已初始化的管理员账号')
		}
		if inst.s3_api_addr.trim_space() == '' {
			return error('开启 S3 接口时必须填写监听地址')
		}
		if inst.s3_api_access_key.trim_space() == '' {
			return error('开启 S3 接口时 Access Key 不能为空')
		}
		if inst.effective_blob_store_backend() == 's3' {
			uri := inst.blob_store_uri.trim_space()
			if !uri.starts_with('s3://') || uri.len <= 5 {
				return error('远端 S3 Blob Store 地址必须以 s3:// 开头（例如 s3://bucket/prefix）')
			}
		}
	}
	if inst.config_path.trim_space() != '' && !os.is_file(os.abs_path(expand_home(inst.config_path.trim_space()))) {
		return error('配置文件不存在: ${inst.config_path}')
	}
}
