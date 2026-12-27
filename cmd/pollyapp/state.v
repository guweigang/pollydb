module main

import cmd.pollyapp.core
import time
import ui

struct DatabaseLoad {
	databases []core.DatabaseInfo
	error_msg string
}

enum ModalKind {
	none_
	settings
	new_instance
	new_db
	bootstrap
	logs_help
	about
	updates
}

struct SettingsDraft {
mut:
	editing_id           string
	name                 string
	pg_port              string
	github_api_enabled   bool = true
	http_addr            string
	s3_api_enabled       bool
	s3_api_addr          string
	s3_api_region        string
	s3_api_access_key    string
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
	trust_local          bool
	db_user              string
	pollyd_path          string
	polly_path           string
	psql_path            string
	error_msg            string
}

struct NewDbDraft {
mut:
	name        string
	engine      string = 'pollytree'
	custom_path string
	error_msg   string
}

struct BootstrapDraft {
mut:
	username  string = 'admin'
	password  string
	error_msg string
}

struct InspectorState {
mut:
	open                bool
	width               f64 = 560.0
	db_name             string
	active_branch       string = 'main'
	tab_state           ui.TabBarState = ui.TabBarState{
		selected: 'branches'
	}
	// Branches tab
	branches            []core.BranchInfo
	history             []core.ChangeEvent
	branches_loading    bool
	branches_err        string
	selected_branch_row int = -1
	branch_hover_row    int = -1
	branch_sort_col     int = -1
	branch_sort_dir     ui.TableSortDirection
	new_branch_name     string
	// S3 files tab
	s3_files            []core.S3ObjectItem
	s3_loading          bool
	s3_err              string
	s3_prefix           string
	selected_s3_row     int = -1
	s3_hover_row        int = -1
	s3_sort_col         int = -1
	s3_sort_dir         ui.TableSortDirection
	confirm_delete_s3   bool
	// Feedback line inside sheet
	feedback            string
	feedback_is_err     bool
}

@[heap]
struct PollyApp {
mut:
	config_path    string
	config         core.AppConfig
	bins           core.ResolvedBinaries
	assets         AppAssets
	manager        &core.ProcessManager = unsafe { nil }
	databases      []core.DatabaseInfo
	selected_db    string
	last_db_click  string
	last_click_ms  i64
	status_banner  string
	status_is_err  bool
	modal          ModalKind = .none_
	settings_draft SettingsDraft
	new_db_draft   NewDbDraft
	bootstrap        BootstrapDraft
	inspector        InspectorState
	update_result    core.UpdateCheckResult
	confirm_delete   bool
	last_tray_sig    string
	system_dark      bool
	resizing_sidebar bool
	closing          bool
	database_loading   bool
	database_result    chan DatabaseLoad
	port_probe_done    chan bool = chan bool{cap: 1}
	port_probing       bool
	last_port_probe_ms i64
}

const polly_app_state = &PollyApp{}

fn get_app() &PollyApp {
	return unsafe { polly_app_state }
}

fn (mut app PollyApp) init() {
	app.config_path = core.default_config_path()
	app.config = core.load_config(app.config_path) or { core.default_app_config() }
	app.bins = core.resolve_binaries(app.config)
	app.assets = prepare_assets()
	app.manager = core.new_process_manager()
	app.system_dark = platform_is_system_dark()
	app.refresh_databases()
	if app.bins.pollyd == '' {
		app.set_error('未检测到 pollyd，请先运行 make pollyd 或在 Server Settings 中指定路径')
	} else if app.bins.pollyd_bundled && app.bins.polly_bundled {
		app.set_status('就绪（已加载内置 polly & pollyd）· 双击数据库卡片连接终端')
	} else {
		app.set_status('就绪 · 双击数据库卡片或点击 Connect... 打开终端连接')
	}
}

fn (app &PollyApp) effective_sidebar_width(total_width f64) f64 {
	min_w := 160.0
	mut max_w := total_width - 360.0
	if max_w < min_w {
		max_w = min_w
	}
	if max_w > 420.0 {
		max_w = 420.0
	}
	w := if app.config.sidebar_width > 0 { app.config.sidebar_width } else { 224.0 }
	if w < min_w {
		return min_w
	}
	if w > max_w {
		return max_w
	}
	return w
}

fn (mut app PollyApp) set_sidebar_width(raw_x f64, total_width f64) {
	min_w := 160.0
	mut max_w := total_width - 360.0
	if max_w < min_w {
		max_w = min_w
	}
	if max_w > 420.0 {
		max_w = 420.0
	}
	mut clamped := raw_x
	if clamped < min_w {
		clamped = min_w
	}
	if clamped > max_w {
		clamped = max_w
	}
	app.config.sidebar_width = clamped
}

fn (mut app PollyApp) set_theme(mode string) {
	if mode !in ['system', 'light', 'dark'] {
		return
	}
	app.config.theme = mode
	app.system_dark = platform_is_system_dark()
	platform_apply_window_theme(mode)
	app.persist_config()
	app.sync_tray_menu(true)
	app.set_status('已切换主题: ${theme_mode_label(mode)}')
}

fn (mut app PollyApp) cycle_theme() {
	next := match app.config.theme {
		'system' { 'light' }
		'light' { 'dark' }
		else { 'system' }
	}
	app.set_theme(next)
}

fn (app &PollyApp) current_instance() core.InstanceConfig {
	for inst in app.config.instances {
		if inst.id == app.config.selected_id {
			return inst
		}
	}
	if app.config.instances.len > 0 {
		return app.config.instances[0]
	}
	return core.default_app_config().instances[0]
}

fn (app &PollyApp) find_instance(id string) ?core.InstanceConfig {
	for inst in app.config.instances {
		if inst.id == id {
			return inst
		}
	}
	return none
}

fn (mut app PollyApp) current_runtime() core.InstanceRuntime {
	inst := app.current_instance()
	return app.manager.cached_snapshot(inst.id, inst.pg_port)
}

fn (mut app PollyApp) schedule_port_probes() {
	if app.port_probing {
		mut done := false
		if app.port_probe_done.try_pop(mut &done) != .success {
			return
		}
		app.port_probing = false
	}
	now := time.ticks()
	if app.last_port_probe_ms != 0 && now - app.last_port_probe_ms < 1500 {
		return
	}
	app.last_port_probe_ms = now
	app.port_probing = true
	instances := app.config.instances.clone()
	done := app.port_probe_done
	mut manager := app.manager
	spawn fn [instances, done] (mut manager core.ProcessManager) {
		for inst in instances {
			manager.snapshot(inst.id, inst.pg_port)
		}
		done <- true
		ui.request_refresh()
	}(mut manager)
}

fn (mut app PollyApp) persist_config() {
	core.save_config(app.config_path, app.config) or {
		app.set_error('保存配置失败: ${err}')
	}
}

fn (mut app PollyApp) set_status(msg string) {
	app.status_banner = msg
	app.status_is_err = false
}

fn (mut app PollyApp) set_error(msg string) {
	app.status_banner = msg
	app.status_is_err = true
}

fn (mut app PollyApp) select_instance(id string) {
	if app.config.selected_id == id {
		return
	}
	inst := app.find_instance(id) or { return }
	app.config.selected_id = inst.id
	app.selected_db = ''
	app.databases = []
	app.last_db_click = ''
	app.inspector.open = false
	app.confirm_delete = false
	app.set_status('已切换到实例: ${inst.name}')
	app.load_databases_in_background()
	app.persist_config()
}

fn (mut app PollyApp) load_databases_in_background() {
	// Each request has its own result channel. A newer request replaces the
	// channel the UI reads, so late replies can never overwrite its list.
	result := chan DatabaseLoad{cap: 1}
	app.database_result = result
	app.database_loading = true
	inst := app.current_instance()
	polly_bin := app.bins.polly
	spawn fn [inst, polly_bin, result] () {
		result <- read_database_list(polly_bin, inst)
		ui.request_refresh()
	}()
}

fn read_database_list(polly_bin string, inst core.InstanceConfig) DatabaseLoad {
	dbs := core.list_databases(polly_bin, inst) or {
		return DatabaseLoad{error_msg: err.msg()}
	}
	return DatabaseLoad{databases: dbs}
}

fn (mut app PollyApp) apply_database_updates() {
	mut result := DatabaseLoad{}
	if app.database_loading && app.database_result.try_pop(mut &result) == .success {
		app.apply_database_list(result)
	}
}

fn (mut app PollyApp) refresh_databases() {
	app.apply_database_list(read_database_list(app.bins.polly, app.current_instance()))
}

fn (mut app PollyApp) apply_database_list(result DatabaseLoad) {
	app.database_loading = false
	if result.error_msg != '' {
		app.databases = [
			core.DatabaseInfo{
				id:              'system-postgres'
				connection_name: 'postgres'
				engine:          'system'
				default_branch:  'main'
				state:           'open'
				is_system:       true
			},
		]
		if app.selected_db == '' {
			app.selected_db = 'postgres'
		}
		if app.bins.polly == '' {
			app.set_error('未找到 polly，仅显示默认维护库 postgres')
		}
		return
	}
	app.databases = result.databases
	if app.databases.len > 0 && !app.databases.any(it.connection_name == app.selected_db) {
		app.selected_db = app.databases[0].connection_name
	}
}

fn (mut app PollyApp) start_instance(inst core.InstanceConfig) {
	app.bins = core.resolve_binaries(app.config)
	app.manager.clear_bootstrap_flag(inst.id)
	mut dbs := []core.DatabaseInfo{}
	if inst.s3_api_enabled && inst.effective_blob_store_backend() == 's3' {
		dbs = core.list_databases(app.bins.polly, inst) or { []core.DatabaseInfo{} }
	}
	app.manager.start_with_databases(inst, app.bins.pollyd, dbs, fn () {
		ui.request_refresh()
	}) or {
		app.set_error('启动失败: ${err}')
		return
	}
	app.set_status('正在启动 ${inst.name} (端口 ${inst.pg_port})...')
	target_id := inst.id
	ui.after(0.8, fn [target_id] () {
		mut a := get_app()
		if a.config.selected_id == target_id && a.current_runtime().status == .running {
			a.load_databases_in_background()
		}
	})
}

fn (mut app PollyApp) start_current_instance() {
	app.start_instance(app.current_instance())
}

fn (mut app PollyApp) stop_instance_by_id(id string) {
	inst := app.find_instance(id) or { return }
	app.set_status('正在停止 ${inst.name}...')
	spawn fn [inst] () {
		mut a := get_app()
		a.manager.stop_instance(inst, fn () {
			ui.request_refresh()
		}) or {
			a.set_error('停止失败: ${err}')
			ui.request_refresh()
			return
		}
		a.set_status('实例已停止')
		ui.request_refresh()
	}()
}

fn (mut app PollyApp) stop_current_instance() {
	app.stop_instance_by_id(app.current_instance().id)
}

fn (mut app PollyApp) toggle_instance_by_id(id string) {
	inst := app.find_instance(id) or { return }
	rt := app.manager.snapshot(inst.id, inst.pg_port)
	if rt.status == .running || rt.status == .starting {
		app.stop_instance_by_id(id)
	} else {
		app.start_instance(inst)
	}
}

fn (mut app PollyApp) handle_database_click(db_name string) {
	now_ms := time.ticks()
	is_double := app.last_db_click == db_name && (now_ms - app.last_click_ms) <= 380
	app.selected_db = db_name
	app.last_db_click = db_name
	app.last_click_ms = now_ms
	if is_double {
		app.last_click_ms = 0
		app.connect_selected_database()
	} else {
		app.set_status('已选中数据库: ${db_name}（双击或点击 Connect... 连接）')
	}
}

fn (mut app PollyApp) connect_selected_database() {
	inst := app.current_instance()
	rt := app.current_runtime()
	if rt.status != .running {
		app.set_error('实例 ${inst.name} 尚未运行，请先点击 Start 启动服务')
		return
	}
	db_name := if app.selected_db != '' { app.selected_db } else { 'postgres' }
	app.bins = core.resolve_binaries(app.config)
	cmd := core.open_terminal_psql(app.bins.psql, inst, db_name) or {
		fallback := core.build_psql_command(app.bins.psql, inst, db_name)
		ui.set_clipboard_text(fallback)
		app.set_error('${err}（已将连接命令复制到剪贴板）')
		return
	}
	app.set_status('已在 Terminal 中连接 ${db_name}: ${cmd}')
}

fn (mut app PollyApp) open_settings_modal(is_new bool) {
	app.confirm_delete = false
	if is_new {
		tpl := core.new_instance_template(app.config.instances)
		app.settings_draft = SettingsDraft{
			editing_id:           tpl.id
			name:                 tpl.name
			pg_port:              tpl.pg_port.str()
			github_api_enabled:   tpl.github_api_enabled
			http_addr:            tpl.http_addr
			s3_api_enabled:       tpl.s3_api_enabled
			s3_api_addr:          tpl.s3_api_addr
			s3_api_region:        tpl.s3_api_region
			s3_api_access_key:    tpl.s3_api_access_key
			s3_api_secret_key:    tpl.s3_api_secret_key
			s3_api_user:          tpl.s3_api_user
			blob_store_backend:   tpl.effective_blob_store_backend()
			blob_store_uri:       tpl.blob_store_uri
			blob_store_endpoint:  tpl.blob_store_endpoint
			blob_store_region:    tpl.blob_store_region
			blob_store_cache_dir: tpl.blob_store_cache_dir
			meta_dir:             tpl.meta_dir
			data_dir:             tpl.data_dir
			config_path:          ''
			trust_local:          tpl.trust_local
			db_user:              ''
			pollyd_path:          app.config.pollyd_path
			polly_path:           app.config.polly_path
			psql_path:            app.config.psql_path
		}
		app.modal = .new_instance
	} else {
		inst := app.current_instance()
		app.settings_draft = SettingsDraft{
			editing_id:           inst.id
			name:                 inst.name
			pg_port:              inst.pg_port.str()
			github_api_enabled:   inst.github_api_enabled
			http_addr:            inst.http_addr
			s3_api_enabled:       inst.s3_api_enabled
			s3_api_addr:          inst.s3_api_addr
			s3_api_region:        inst.s3_api_region
			s3_api_access_key:    inst.s3_api_access_key
			s3_api_secret_key:    inst.s3_api_secret_key
			s3_api_user:          inst.s3_api_user
			blob_store_backend:   inst.effective_blob_store_backend()
			blob_store_uri:       inst.blob_store_uri
			blob_store_endpoint:  inst.blob_store_endpoint
			blob_store_region:    inst.blob_store_region
			blob_store_cache_dir: inst.blob_store_cache_dir
			meta_dir:             inst.effective_meta_dir()
			data_dir:             inst.effective_data_dir()
			config_path:          inst.config_path
			trust_local:          inst.trust_local
			db_user:              inst.db_user
			pollyd_path:          app.config.pollyd_path
			polly_path:           app.config.polly_path
			psql_path:            app.config.psql_path
		}
		app.modal = .settings
	}
}

fn (mut app PollyApp) open_new_db_modal() {
	app.new_db_draft = NewDbDraft{
		engine: 'pollytree'
	}
	app.modal = .new_db
}

fn (mut app PollyApp) open_bootstrap_modal() {
	inst := app.current_instance()
	user := if inst.db_user.trim_space() != '' { inst.db_user.trim_space() } else { 'admin' }
	app.bootstrap = BootstrapDraft{
		username: user
		password: ''
	}
	app.modal = .bootstrap
}

fn (mut app PollyApp) open_logs_modal() {
	app.modal = .logs_help
}

fn (mut app PollyApp) open_about_modal() {
	app.confirm_delete = false
	app.modal = .about
}

fn (mut app PollyApp) start_update_check() {
	app.confirm_delete = false
	app.modal = .updates
	app.update_result = core.UpdateCheckResult{
		state:           .checking
		current_version: core.app_version
		download_url:    core.app_website_url
		message:         '正在检查更新，请稍候...'
	}
	custom_url := app.config.update_url
	spawn fn [custom_url] () {
		res := core.check_for_updates(core.app_version, custom_url)
		mut a := get_app()
		a.update_result = res
		ui.request_refresh()
	}()
}

fn (mut app PollyApp) close_modal() {
	app.modal = .none_
}

fn (app &PollyApp) inspected_database() core.DatabaseInfo {
	target := if app.inspector.db_name != '' { app.inspector.db_name } else { app.selected_db }
	for db in app.databases {
		if db.connection_name == target {
			return db
		}
	}
	return core.DatabaseInfo{
		connection_name: target
		default_branch:  'main'
	}
}

fn (mut app PollyApp) open_inspector(initial_tab string) {
	if app.selected_db == '' {
		app.set_error('请先选择一个数据库')
		return
	}
	db := app.inspected_database_by_name(app.selected_db)
	app.inspector.open = true
	app.inspector.db_name = db.connection_name
	app.inspector.active_branch = if db.default_branch != '' { db.default_branch } else { 'main' }
	app.inspector.tab_state = ui.TabBarState{
		selected: if initial_tab == 's3' { 's3' } else { 'branches' }
	}
	app.inspector.selected_branch_row = -1
	app.inspector.selected_s3_row = -1
	app.inspector.confirm_delete_s3 = false
	app.inspector.feedback = ''
	app.inspector.feedback_is_err = false
	app.load_inspector_branches()
	app.load_inspector_s3_files()
}

fn (app &PollyApp) inspected_database_by_name(name string) core.DatabaseInfo {
	for db in app.databases {
		if db.connection_name == name {
			return db
		}
	}
	return core.DatabaseInfo{
		connection_name: name
		default_branch:  'main'
	}
}

fn (mut app PollyApp) close_inspector() {
	app.inspector.open = false
	app.inspector.confirm_delete_s3 = false
}

fn (mut app PollyApp) set_inspector_feedback(msg string, is_err bool) {
	app.inspector.feedback = msg
	app.inspector.feedback_is_err = is_err
}

fn (mut app PollyApp) load_inspector_branches() {
	db := app.inspected_database()
	if db.is_system || db.engine != 'pollytree' {
		app.inspector.branches = []core.BranchInfo{}
		app.inspector.history = []core.ChangeEvent{}
		app.inspector.branches_loading = false
		app.inspector.branches_err = ''
		return
	}
	app.inspector.branches_loading = true
	app.inspector.branches_err = ''
	polly_bin := app.bins.polly
	inst := app.current_instance()
	repo_dir := db.location
	db_id := db.id
	db_name := db.connection_name
	spawn fn [polly_bin, inst, repo_dir, db_id, db_name] () {
		branches := core.list_branches(polly_bin, inst, repo_dir) or {
			mut a := get_app()
			if a.inspector.db_name == db_name {
				a.inspector.branches = []core.BranchInfo{}
				a.inspector.branches_loading = false
				a.inspector.branches_err = '加载分支失败: ${err}'
				ui.request_refresh()
			}
			return
		}
		history := core.list_database_history(polly_bin, inst, db_id) or { []core.ChangeEvent{} }
		mut a := get_app()
		if a.inspector.db_name == db_name {
			a.inspector.branches = branches
			a.inspector.history = history
			a.inspector.branches_loading = false
			a.inspector.branches_err = ''
			for idx, b in branches {
				if b.is_current {
					a.inspector.active_branch = b.name
					if a.inspector.selected_branch_row < 0 {
						a.inspector.selected_branch_row = idx
					}
					break
				}
			}
			ui.request_refresh()
		}
	}()
}

fn (mut app PollyApp) load_inspector_s3_files() {
	inst := app.current_instance()
	db := app.inspected_database()
	if db.is_system || db.engine != 'pollytree' || !inst.s3_api_enabled {
		app.inspector.s3_files = []core.S3ObjectItem{}
		app.inspector.s3_loading = false
		app.inspector.s3_err = ''
		return
	}
	rt := app.manager.snapshot(inst.id, inst.pg_port)
	if rt.status != .running {
		app.inspector.s3_files = []core.S3ObjectItem{}
		app.inspector.s3_loading = false
		return
	}
	app.inspector.s3_loading = true
	app.inspector.s3_err = ''
	app.inspector.confirm_delete_s3 = false
	bucket := db.connection_name
	branch := if app.inspector.active_branch != '' { app.inspector.active_branch } else { 'main' }
	prefix := app.inspector.s3_prefix
	spawn fn [inst, bucket, branch, prefix] () {
		files := core.list_s3_files(inst, bucket, branch, prefix) or {
			mut a := get_app()
			if a.inspector.db_name == bucket {
				a.inspector.s3_files = []core.S3ObjectItem{}
				a.inspector.s3_loading = false
				a.inspector.s3_err = '读取 S3 文件列表失败: ${err}'
				ui.request_refresh()
			}
			return
		}
		mut a := get_app()
		if a.inspector.db_name == bucket {
			a.inspector.s3_files = files
			a.inspector.s3_loading = false
			a.inspector.s3_err = ''
			if a.inspector.selected_s3_row >= files.len {
				a.inspector.selected_s3_row = -1
			}
			ui.request_refresh()
		}
	}()
}

fn (mut app PollyApp) sort_inspector_branches(col int, dir ui.TableSortDirection) {
	app.inspector.branch_sort_col = col
	app.inspector.branch_sort_dir = dir
	if col != 0 || dir == .none {
		return
	}
	if dir == .ascending {
		app.inspector.branches.sort(a.name < b.name)
	} else {
		app.inspector.branches.sort(a.name > b.name)
	}
}

fn (mut app PollyApp) sort_inspector_s3_files(col int, dir ui.TableSortDirection) {
	app.inspector.s3_sort_col = col
	app.inspector.s3_sort_dir = dir
	if dir == .none {
		return
	}
	match col {
		0 {
			if dir == .ascending {
				app.inspector.s3_files.sort(a.display_key < b.display_key)
			} else {
				app.inspector.s3_files.sort(a.display_key > b.display_key)
			}
		}
		1 {
			if dir == .ascending {
				app.inspector.s3_files.sort(a.size < b.size)
			} else {
				app.inspector.s3_files.sort(a.size > b.size)
			}
		}
		2 {
			if dir == .ascending {
				app.inspector.s3_files.sort(a.last_modified < b.last_modified)
			} else {
				app.inspector.s3_files.sort(a.last_modified > b.last_modified)
			}
		}
		else {}
	}
}

fn (mut app PollyApp) remove_current_instance() {
	if app.config.instances.len <= 1 {
		app.set_error('至少保留一个服务器实例')
		return
	}
	inst := app.current_instance()
	rt := app.current_runtime()
	if rt.status == .running && !rt.external {
		app.manager.stop(inst.id, fn () {}) or {}
	}
	app.config.instances = app.config.instances.filter(it.id != inst.id)
	app.config.selected_id = app.config.instances[0].id
	app.confirm_delete = false
	app.persist_config()
	app.refresh_databases()
	app.set_status('已移除实例配置: ${inst.name}（数据目录保留在磁盘）')
}
