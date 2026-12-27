module main

import cmd.pollyapp.core
import os
import strconv
import time
import ui

const window_title = 'PollyDB'
const window_width = 860
const window_height = 580

fn build_screen() ui.Element {
	mut app := get_app()
	frame := ui.bounds()
	app.schedule_port_probes()
	app.apply_database_updates()

	// Sync system dark mode if following OS appearance.
	if app.config.theme == 'system' {
		app.system_dark = platform_is_system_dark()
	}

	// Keep the macOS menu bar status item synced whenever instance states change.
	app.sync_tray_menu(false)

	// If background pollyd exited asking for auth-bootstrap, surface the modal once.
	rt := app.current_runtime()
	if rt.needs_bootstrap && app.modal == .none_ {
		app.manager.clear_bootstrap_flag(app.current_instance().id)
		app.open_bootstrap_modal()
	}

	p := app.palette()
	sb_width := app.effective_sidebar_width(frame.width)
	mut root_children := [
		build_sidebar(mut app, frame, sb_width),
		build_main_pane(mut app, frame, sb_width),
		build_sidebar_resizer(app, frame, sb_width),
	]
	root_children << build_inspector_sheet(app, frame)
	root_children << build_modal_overlay(mut app, frame)
	return ui.screen(p.main_bg, root_children)
}

fn handle_event(event string) {
	mut app := get_app()

	// Draggable sidebar splitter events: pointer:<phase>:sidebar-resizer:<x>:<y>
	if event.starts_with('pointer:') && event.contains(':sidebar-resizer:') {
		parts := event.split(':')
		if parts.len >= 5 {
			phase := parts[1]
			px := strconv.atof64(parts[3]) or { return }
			frame := ui.bounds()
			match phase {
				'down' {
					app.resizing_sidebar = true
					app.set_sidebar_width(px, frame.width)
					ui.refresh()
				}
				'drag' {
					app.resizing_sidebar = true
					app.set_sidebar_width(px, frame.width)
					ui.refresh()
				}
				'up' {
					app.resizing_sidebar = false
					app.set_sidebar_width(px, frame.width)
					app.persist_config()
					ui.refresh()
				}
				else {}
			}
		}
		return
	}

	if event.starts_with('inst-select:') {
		app.select_instance(event.all_after('inst-select:'))
		ui.refresh()
		return
	}
	if event.starts_with('db-select:') {
		app.handle_database_click(event.all_after('db-select:'))
		ui.refresh()
		return
	}
	if event.starts_with('tray-toggle:') {
		app.toggle_instance_by_id(event.all_after('tray-toggle:'))
		app.sync_tray_menu(true)
		ui.refresh()
		return
	}

	// Route vlang/ui built-in inspector components (ui.sheet, ui.tab_bar, ui.data_table)
	if app.inspector.open && handle_inspector_component_event(mut app, event) {
		ui.refresh()
		return
	}

	match event {
		// Menu bar tray actions
		'tray-open' {
			platform_show_main_window()
		}
		'tray-preferences' {
			platform_show_main_window()
			app.open_settings_modal(false)
		}
		'tray-check-updates' {
			platform_show_main_window()
			app.start_update_check()
		}
		'tray-about' {
			platform_show_main_window()
			app.open_about_modal()
		}
		'tray-quit' {
			app.closing = true
			platform_prepare_quit()
			app.manager.stop_all()
			ui.remove_tray()
			ui.quit()
			return
		}
		// Theme switching
		'btn-cycle-theme' {
			app.cycle_theme()
		}
		'theme-system' {
			app.set_theme('system')
		}
		'theme-light' {
			app.set_theme('light')
		}
		'theme-dark' {
			app.set_theme('dark')
		}
		// Sidebar actions
		'btn-add-instance' {
			app.open_settings_modal(true)
		}
		'btn-remove-instance' {
			if !app.confirm_delete {
				app.confirm_delete = true
				app.set_status('再次点击红色「确认删」按钮移除当前实例配置（不删除磁盘数据）')
			} else {
				app.remove_current_instance()
				app.sync_tray_menu(true)
			}
		}
		// Header actions
		'btn-start' {
			app.confirm_delete = false
			app.start_current_instance()
			app.sync_tray_menu(true)
		}
		'btn-stop' {
			app.confirm_delete = false
			app.stop_current_instance()
			app.sync_tray_menu(true)
		}
		'btn-connect' {
			app.confirm_delete = false
			app.connect_selected_database()
		}
		'btn-inspect-db' {
			app.confirm_delete = false
			app.open_inspector('branches')
		}
		'insp-new-branch' {
			app.inspector.new_branch_name = ui.text('insp-new-branch')
		}
		'insp-branch-select' {
			target := ui.text('insp-branch-select').trim_space()
			if target != '' && target != app.inspector.active_branch {
				handle_inspector_switch_branch_to(mut app, target)
			}
		}
		'insp-s3-branch-select' {
			target := ui.text('insp-s3-branch-select').trim_space()
			if target != '' && target != app.inspector.active_branch {
				app.inspector.active_branch = target
				app.inspector.selected_s3_row = -1
				app.inspector.confirm_delete_s3 = false
				app.set_inspector_feedback('', false)
				app.load_inspector_s3_files()
			}
		}
		'insp-s3-prefix' {
			app.inspector.s3_prefix = ui.text('insp-s3-prefix')
		}
		'btn-insp-refresh-branches' {
			app.set_inspector_feedback('', false)
			app.load_inspector_branches()
		}
		'btn-insp-create-branch' {
			handle_inspector_create_branch(mut app)
		}
		'btn-insp-switch-branch' {
			handle_inspector_switch_branch(mut app)
		}
		'btn-insp-refresh-s3' {
			app.inspector.s3_prefix = ui.text('insp-s3-prefix')
			app.set_inspector_feedback('', false)
			app.load_inspector_s3_files()
		}
		'btn-insp-s3-upload' {
			handle_inspector_s3_upload(mut app)
		}
		'btn-insp-s3-download' {
			handle_inspector_s3_download(mut app)
		}
		'btn-insp-s3-copy' {
			handle_inspector_s3_copy(mut app)
		}
		'btn-insp-s3-delete' {
			handle_inspector_s3_delete(mut app)
		}
		'btn-insp-open-settings' {
			app.close_inspector()
			app.open_settings_modal(false)
		}
		'btn-insp-start-instance' {
			app.start_current_instance()
			app.sync_tray_menu(true)
		}
		'btn-settings' {
			app.open_settings_modal(false)
		}
		'btn-pill-github' {
			inst := app.current_instance()
			if inst.github_api_enabled {
				url := 'http://${inst.http_addr}'
				ui.set_clipboard_text(url)
				if app.current_runtime().status == .running {
					app.set_status('已复制 GitHub RESTful 接口地址: ${url}')
				} else {
					app.set_status('已复制 ${url}（实例未启动，请先点击 Start 启动服务）')
				}
			} else {
				app.open_settings_modal(false)
			}
		}
		'btn-pill-s3' {
			inst := app.current_instance()
			if inst.s3_api_enabled {
				url := 'http://${inst.s3_api_addr}'
				ui.set_clipboard_text(url)
				if app.current_runtime().status == .running {
					app.set_status('已复制 S3 接口地址: ${url}')
				} else {
					app.set_status('已复制 ${url}（实例未启动，请先点击 Start 启动服务）')
				}
			} else {
				app.open_settings_modal(false)
			}
		}
		'btn-pill-blob' {
			inst := app.current_instance()
			addr := inst.effective_blob_store_display()
			ui.set_clipboard_text(addr)
			app.set_status('已复制 Blob Store 地址: ${addr}')
		}
		'btn-new-db' {
			app.confirm_delete = false
			app.open_new_db_modal()
		}
		'btn-logs-help', 'btn-open-logs-bar' {
			app.confirm_delete = false
			app.open_logs_modal()
		}
		'btn-open-about' {
			app.open_about_modal()
		}
		'btn-about-check-updates', 'btn-recheck-updates' {
			app.start_update_check()
		}
		'btn-open-pollydb-site' {
			core.open_external_url(core.app_website_url) or {
				ui.set_clipboard_text(core.app_website_url)
				app.set_error('无法打开浏览器，已复制官网地址: ${core.app_website_url}')
			}
		}
		'btn-open-bullsoft-site' {
			core.open_external_url(core.app_bullsoft_url) or {
				ui.set_clipboard_text(core.app_bullsoft_url)
				app.set_error('无法打开浏览器，已复制地址: ${core.app_bullsoft_url}')
			}
		}
		'btn-open-update-download' {
			target := if app.update_result.download_url != '' {
				app.update_result.download_url
			} else {
				core.app_website_url
			}
			core.open_external_url(target) or {
				ui.set_clipboard_text(target)
				app.set_error('无法打开浏览器，已复制下载链接: ${target}')
			}
		}
		'btn-refresh-dbs' {
			app.bins = core.resolve_binaries(app.config)
			app.refresh_databases()
			app.set_status('已刷新数据库列表（共 ${app.databases.len} 个）')
		}
		// Modal dismiss
		'modal-cancel', 'modal-close-x', 'modal-backdrop' {
			app.close_modal()
		}
		// Settings modal fields
		'set-name' {
			app.settings_draft.name = ui.text('set-name')
		}
		'set-pg-port' {
			app.settings_draft.pg_port = ui.text('set-pg-port')
		}
		'set-github-enabled' {
			app.settings_draft.github_api_enabled = !app.settings_draft.github_api_enabled
		}
		'set-http-addr' {
			app.settings_draft.http_addr = ui.text('set-http-addr')
		}
		'set-s3-enabled' {
			app.settings_draft.s3_api_enabled = !app.settings_draft.s3_api_enabled
			if app.settings_draft.s3_api_enabled && app.settings_draft.trust_local {
				app.settings_draft.trust_local = false
				if app.settings_draft.db_user.trim_space() == '' {
					app.settings_draft.db_user = 'admin'
				}
				app.settings_draft.error_msg = 'S3 接口需要认证模式，已自动关闭本地免密'
			} else {
				app.settings_draft.error_msg = ''
			}
		}
		'set-s3-addr' {
			app.settings_draft.s3_api_addr = ui.text('set-s3-addr')
		}
		'set-s3-region' {
			app.settings_draft.s3_api_region = ui.text('set-s3-region')
		}
		'set-s3-ak' {
			app.settings_draft.s3_api_access_key = ui.text('set-s3-ak')
		}
		'set-s3-sk' {
			app.settings_draft.s3_api_secret_key = ui.text('set-s3-sk')
		}
		'set-blob-local' {
			app.settings_draft.blob_store_backend = 'local'
			app.settings_draft.error_msg = ''
		}
		'set-blob-s3' {
			app.settings_draft.blob_store_backend = 's3'
			app.settings_draft.error_msg = ''
		}
		'set-blob-uri' {
			app.settings_draft.blob_store_uri = ui.text('set-blob-uri')
		}
		'set-blob-ep' {
			app.settings_draft.blob_store_endpoint = ui.text('set-blob-ep')
		}
		'set-blob-region' {
			app.settings_draft.blob_store_region = ui.text('set-blob-region')
		}
		'set-blob-cache' {
			app.settings_draft.blob_store_cache_dir = ui.text('set-blob-cache')
		}
		'set-meta-dir' {
			app.settings_draft.meta_dir = ui.text('set-meta-dir')
		}
		'set-data-dir' {
			app.settings_draft.data_dir = ui.text('set-data-dir')
		}
		'set-config-path' {
			app.settings_draft.config_path = ui.text('set-config-path')
		}
		'set-db-user' {
			app.settings_draft.db_user = ui.text('set-db-user')
		}
		'set-pollyd-path' {
			app.settings_draft.pollyd_path = ui.text('set-pollyd-path')
		}
		'set-polly-path' {
			app.settings_draft.polly_path = ui.text('set-polly-path')
		}
		'set-trust-local' {
			app.settings_draft.trust_local = !app.settings_draft.trust_local
			if app.settings_draft.trust_local && app.settings_draft.s3_api_enabled {
				app.settings_draft.s3_api_enabled = false
				app.settings_draft.error_msg = '启用本地免密模式时已自动关闭 S3 接口'
			} else {
				app.settings_draft.error_msg = ''
			}
		}
		'btn-open-bootstrap-from-settings' {
			app.open_bootstrap_modal()
		}
		'btn-settings-save' {
			save_settings_draft(mut app)
		}
		// New DB modal fields
		'newdb-name' {
			app.new_db_draft.name = ui.text('newdb-name')
		}
		'newdb-path' {
			app.new_db_draft.custom_path = ui.text('newdb-path')
		}
		'newdb-engine-pollytree' {
			app.new_db_draft.engine = 'pollytree'
		}
		'newdb-engine-file' {
			app.new_db_draft.engine = 'file'
		}
		'btn-newdb-create' {
			submit_new_database(mut app)
		}
		// Bootstrap modal
		'boot-user' {
			app.bootstrap.username = ui.text('boot-user')
		}
		'boot-pass' {
			app.bootstrap.password = ui.text('boot-pass')
		}
		'btn-bootstrap-trust-local' {
			enable_trust_local_and_start(mut app)
		}
		'btn-bootstrap-submit' {
			submit_bootstrap_and_start(mut app)
		}
		// Logs modal copy/clear
		'btn-copy-uri' {
			inst := app.current_instance()
			db_name := if app.selected_db != '' { app.selected_db } else { 'postgres' }
			uri := core.build_connection_uri(inst, db_name)
			ui.set_clipboard_text(uri)
			app.set_status('已复制连接 URI: ${uri}')
		}
		'btn-copy-psql' {
			inst := app.current_instance()
			db_name := if app.selected_db != '' { app.selected_db } else { 'postgres' }
			cmd := core.build_psql_command(app.bins.psql, inst, db_name)
			ui.set_clipboard_text(cmd)
			app.set_status('已复制终端连接命令')
		}
		'btn-copy-github' {
			inst := app.current_instance()
			if inst.github_api_enabled {
				url := 'http://${inst.http_addr}'
				ui.set_clipboard_text(url)
				app.set_status('已复制 GitHub RESTful 接口地址: ${url}')
			} else {
				app.set_status('当前实例未开启 GitHub RESTful 接口')
			}
		}
		'btn-copy-s3' {
			inst := app.current_instance()
			if inst.s3_api_enabled {
				info := 'endpoint=http://${inst.s3_api_addr} region=${inst.s3_api_region} access_key=${inst.s3_api_access_key} secret_key=${inst.s3_api_secret_key}'
				ui.set_clipboard_text(info)
				app.set_status('已复制 S3 接口地址与凭证信息')
			} else {
				app.set_status('当前实例未开启 S3 接口')
			}
		}
		'btn-copy-blob' {
			inst := app.current_instance()
			addr := inst.effective_blob_store_display()
			ui.set_clipboard_text(addr)
			app.set_status('已复制 Blob Store 地址: ${addr}')
		}
		'btn-clear-logs' {
			app.manager.clear_logs(app.current_instance().id)
		}
		'btn-copy-logs' {
			rt := app.current_runtime()
			ui.set_clipboard_text(rt.log_lines.join('\n'))
			app.set_status('已复制日志内容到剪贴板')
		}
		else {}
	}
	ui.refresh()
}

fn save_settings_draft(mut app PollyApp) {
	mut d := app.settings_draft
	d.name = ui.text('set-name').trim_space()
	d.pg_port = ui.text('set-pg-port').trim_space()
	d.http_addr = ui.text('set-http-addr').trim_space()
	if d.s3_api_enabled {
		d.s3_api_addr = ui.text('set-s3-addr').trim_space()
		d.s3_api_region = ui.text('set-s3-region').trim_space()
		d.s3_api_access_key = ui.text('set-s3-ak').trim_space()
		d.s3_api_secret_key = ui.text('set-s3-sk').trim_space()
		if d.s3_api_secret_key == '' {
			d.s3_api_secret_key = core.generate_s3_secret()
		}
		if d.blob_store_backend == 's3' {
			d.blob_store_uri = ui.text('set-blob-uri').trim_space()
			d.blob_store_endpoint = ui.text('set-blob-ep').trim_space()
			d.blob_store_region = ui.text('set-blob-region').trim_space()
			d.blob_store_cache_dir = ui.text('set-blob-cache').trim_space()
		}
	}
	d.meta_dir = ui.text('set-meta-dir').trim_space()
	d.data_dir = ui.text('set-data-dir').trim_space()
	d.config_path = ui.text('set-config-path').trim_space()
	if !d.trust_local {
		d.db_user = ui.text('set-db-user').trim_space()
	}
	d.pollyd_path = ui.text('set-pollyd-path').trim_space()
	d.polly_path = ui.text('set-polly-path').trim_space()
	app.settings_draft = d

	port := strconv.atoi(d.pg_port) or {
		app.settings_draft.error_msg = '端口必须是有效整数'
		return
	}
	mut existing_auto_start := false
	mut existing_extra_env := map[string]string{}
	if app.modal != .new_instance {
		if prev := app.find_instance(d.editing_id) {
			existing_auto_start = prev.auto_start
			existing_extra_env = prev.extra_env.clone()
		}
	}
	updated := core.InstanceConfig{
		id:                   d.editing_id
		name:                 d.name
		pg_port:              port
		github_api_enabled:   d.github_api_enabled
		http_addr:            d.http_addr
		s3_api_enabled:       d.s3_api_enabled
		s3_api_addr:          d.s3_api_addr
		s3_api_region:        d.s3_api_region
		s3_api_access_key:    d.s3_api_access_key
		s3_api_secret_key:    d.s3_api_secret_key
		s3_api_user:          d.db_user
		blob_store_backend:   d.blob_store_backend
		blob_store_uri:       d.blob_store_uri
		blob_store_endpoint:  d.blob_store_endpoint
		blob_store_region:    d.blob_store_region
		blob_store_cache_dir: d.blob_store_cache_dir
		meta_dir:             d.meta_dir
		data_dir:             d.data_dir
		config_path:          d.config_path
		trust_local:          d.trust_local
		db_user:              d.db_user
		auto_start:           existing_auto_start
		extra_env:            existing_extra_env
	}
	core.validate_instance_config(updated) or {
		app.settings_draft.error_msg = err.msg()
		return
	}

	app.config.pollyd_path = d.pollyd_path
	app.config.polly_path = d.polly_path
	app.bins = core.resolve_binaries(app.config)

	if app.modal == .new_instance {
		app.config.instances << updated
		app.config.selected_id = updated.id
		app.persist_config()
		app.close_modal()
		app.refresh_databases()
		app.sync_tray_menu(true)
		app.set_status('已新建实例: ${updated.name} (Port ${updated.pg_port})')
		return
	}

	for i, inst in app.config.instances {
		if inst.id == updated.id {
			app.config.instances[i] = updated
			break
		}
	}
	app.persist_config()
	app.close_modal()
	app.refresh_databases()
	app.sync_tray_menu(true)
	rt := app.current_runtime()
	if rt.status == .running {
		app.set_status('设置已保存；请重启实例使新接口/端口配置生效')
	} else {
		app.set_status('设置已保存')
	}
}

fn submit_new_database(mut app PollyApp) {
	name := ui.text('newdb-name').trim_space()
	custom_path := ui.text('newdb-path').trim_space()
	app.new_db_draft.name = name
	app.new_db_draft.custom_path = custom_path
	app.bins = core.resolve_binaries(app.config)

	inst := app.current_instance()
	created_path := core.create_database(app.bins.polly, inst, name, app.new_db_draft.engine,
		custom_path) or {
		app.new_db_draft.error_msg = err.msg()
		return
	}
	app.close_modal()
	app.refresh_databases()
	app.selected_db = name
	app.set_status('已创建数据库 ${name} (${created_path})')
}

fn enable_trust_local_and_start(mut app PollyApp) {
	id := app.current_instance().id
	for i, inst in app.config.instances {
		if inst.id == id {
			app.config.instances[i].trust_local = true
			app.config.instances[i].s3_api_enabled = false
			break
		}
	}
	app.persist_config()
	app.close_modal()
	app.start_current_instance()
}

fn submit_bootstrap_and_start(mut app PollyApp) {
	user := ui.text('boot-user').trim_space()
	pass := ui.text('boot-pass')
	app.bootstrap.username = user
	app.bootstrap.password = pass
	app.bins = core.resolve_binaries(app.config)

	inst := app.current_instance()
	core.bootstrap_admin(app.bins.pollyd, inst, user, pass) or {
		app.bootstrap.error_msg = err.msg()
		return
	}
	for i, item in app.config.instances {
		if item.id == inst.id {
			app.config.instances[i].trust_local = false
			app.config.instances[i].db_user = user
			break
		}
	}
	app.persist_config()
	app.close_modal()
	app.set_status('系统管理员 ${user} 初始化完成，正在启动实例...')
	app.start_current_instance()
}

fn handle_inspector_component_event(mut app PollyApp, event string) bool {
	frame := ui.bounds()
	sheet_cfg := inspector_sheet_config(app, frame, [], 1)
	if new_size := ui.sheet_size_from_pointer(sheet_cfg, event) {
		app.inspector.width = if new_size > 820 { 820.0 } else { new_size }
		return true
	}
	if ev := ui.sheet_event_from_action(sheet_cfg, event) {
		if ev.dismisses() {
			app.close_inspector()
			return true
		}
	}
	layout := ui.sheet_layout(sheet_cfg) or { return false }
	tab_cfg := inspector_tab_bar_config(app, layout.content_width)
	if step := ui.tab_bar_update(tab_cfg, event) {
		prev := app.inspector.tab_state.selected
		app.inspector.tab_state = step.state
		if step.selected && step.state.selected != prev {
			app.set_inspector_feedback('', false)
			app.inspector.confirm_delete_s3 = false
			if step.state.selected == 's3' {
				app.load_inspector_s3_files()
			} else {
				app.load_inspector_branches()
			}
		}
		return true
	}

	// Table events
	if app.inspector.tab_state.selected == 'branches' {
		t_cfg := inspector_branches_table_config(app, ui.rect(0, 0, layout.content_width, 200))
		if te := ui.data_table_event(t_cfg, event) {
			match te.kind {
				.select_row {
					app.inspector.selected_branch_row = te.row
				}
				.hover_row {
					app.inspector.branch_hover_row = te.row
				}
				.sort {
					app.sort_inspector_branches(te.column, te.direction)
				}
				else {}
			}
			return true
		}
	} else {
		s_cfg := inspector_s3_table_config(app, ui.rect(0, 0, layout.content_width, 200))
		if te := ui.data_table_event(s_cfg, event) {
			match te.kind {
				.select_row {
					app.inspector.selected_s3_row = te.row
					app.inspector.confirm_delete_s3 = false
				}
				.hover_row {
					app.inspector.s3_hover_row = te.row
				}
				.sort {
					app.sort_inspector_s3_files(te.column, te.direction)
				}
				else {}
			}
			return true
		}
	}
	return false
}

fn handle_inspector_create_branch(mut app PollyApp) {
	new_name := ui.text('insp-new-branch').trim_space()
	app.inspector.new_branch_name = new_name
	db := app.inspected_database()
	from_branch := if app.inspector.active_branch != '' {
		app.inspector.active_branch
	} else {
		db.default_branch
	}
	core.create_branch(app.bins.polly, app.current_instance(), db.location, new_name,
		from_branch) or {
		app.set_inspector_feedback('建分支失败: ${err}', true)
		return
	}
	app.inspector.new_branch_name = ''
	ui.set_text('insp-new-branch', '')
	app.set_inspector_feedback('已创建分支 ${new_name}（基于 ${from_branch}）', false)
	app.load_inspector_branches()
}

fn handle_inspector_switch_branch(mut app PollyApp) {
	idx := app.inspector.selected_branch_row
	if idx < 0 || idx >= app.inspector.branches.len {
		app.set_inspector_feedback('请先在表格中选中一个分支', true)
		return
	}
	handle_inspector_switch_branch_to(mut app, app.inspector.branches[idx].name)
}

fn handle_inspector_switch_branch_to(mut app PollyApp, target string) {
	db := app.inspected_database()
	core.switch_branch(app.bins.polly, app.current_instance(), db.location, target) or {
		app.set_inspector_feedback('切换分支失败: ${err}', true)
		return
	}
	app.inspector.active_branch = target
	for i, b in app.inspector.branches {
		if b.name == target {
			app.inspector.selected_branch_row = i
			break
		}
	}
	app.set_inspector_feedback('已切换活跃分支为 ${target}', false)
	app.load_inspector_branches()
}

fn handle_scroll(id string) {
	if id == ui.data_table_body_id('inspector-branches-table')
		|| id == ui.data_table_body_id('inspector-history-table')
		|| id == ui.data_table_body_id('inspector-s3-table') {
		ui.request_refresh()
	}
}

fn handle_inspector_s3_upload(mut app PollyApp) {
	chosen := ui.open_file_dialog(ui.FileDialogConfig{
		kind:  .open
		title: '选择要上传到 PollyDB S3 的本地文件'
	})
	if chosen.len == 0 {
		return
	}
	local_path := chosen[0]
	inst := app.current_instance()
	db := app.inspected_database()
	branch := if app.inspector.active_branch != '' { app.inspector.active_branch } else { 'main' }
	prefix := ui.text('insp-s3-prefix').trim_space()
	app.inspector.s3_prefix = prefix
	app.set_inspector_feedback('正在上传 ${os.file_name(local_path)}...', false)
	spawn fn [inst, db, branch, prefix, local_path] () {
		uploaded_key := core.upload_s3_file(inst, db.connection_name, branch, prefix, local_path) or {
			mut a := get_app()
			a.set_inspector_feedback('上传失败: ${err}', true)
			ui.request_refresh()
			return
		}
		mut a := get_app()
		a.set_inspector_feedback('上传成功: ${uploaded_key}', false)
		a.load_inspector_s3_files()
		ui.request_refresh()
	}()
}

fn handle_inspector_s3_download(mut app PollyApp) {
	idx := app.inspector.selected_s3_row
	if idx < 0 || idx >= app.inspector.s3_files.len {
		app.set_inspector_feedback('请先选中要下载的文件', true)
		return
	}
	item := app.inspector.s3_files[idx]
	default_name := os.file_name(item.display_key)
	chosen := ui.save_file_dialog(ui.FileDialogConfig{
		kind:     .save
		title:    '保存 S3 文件到本地'
		filename: default_name
	})
	if chosen.len == 0 {
		return
	}
	dest := chosen[0]
	inst := app.current_instance()
	bucket := app.inspected_database().connection_name
	full_key := item.full_key
	app.set_inspector_feedback('正在下载 ${default_name}...', false)
	spawn fn [inst, bucket, full_key, dest] () {
		core.download_s3_file(inst, bucket, full_key, dest) or {
			mut a := get_app()
			a.set_inspector_feedback('下载失败: ${err}', true)
			ui.request_refresh()
			return
		}
		mut a := get_app()
		a.set_inspector_feedback('已下载至 ${dest}', false)
		ui.request_refresh()
	}()
}

fn handle_inspector_s3_copy(mut app PollyApp) {
	idx := app.inspector.selected_s3_row
	if idx < 0 || idx >= app.inspector.s3_files.len {
		return
	}
	item := app.inspector.s3_files[idx]
	bucket := app.inspected_database().connection_name
	uri := 's3://${bucket}/${item.full_key}'
	ui.set_clipboard_text(uri)
	app.set_inspector_feedback('已复制路径: ${uri}', false)
}

fn handle_inspector_s3_delete(mut app PollyApp) {
	idx := app.inspector.selected_s3_row
	if idx < 0 || idx >= app.inspector.s3_files.len {
		return
	}
	if !app.inspector.confirm_delete_s3 {
		app.inspector.confirm_delete_s3 = true
		app.set_inspector_feedback('再次点击「确认删除」将删除选中对象', true)
		return
	}
	item := app.inspector.s3_files[idx]
	app.inspector.confirm_delete_s3 = false
	inst := app.current_instance()
	bucket := app.inspected_database().connection_name
	full_key := item.full_key
	app.set_inspector_feedback('正在删除 ${item.display_key}...', false)
	spawn fn [inst, bucket, full_key] () {
		core.delete_s3_file(inst, bucket, full_key) or {
			mut a := get_app()
			a.set_inspector_feedback('删除失败: ${err}', true)
			ui.request_refresh()
			return
		}
		mut a := get_app()
		a.inspector.selected_s3_row = -1
		a.set_inspector_feedback('已删除对象', false)
		a.load_inspector_s3_files()
		ui.request_refresh()
	}()
}

fn handle_key(key string) {
	mut app := get_app()
	if key == 'escape' {
		if app.modal != .none_ {
			app.close_modal()
			ui.refresh()
			return
		}
		if app.inspector.open {
			app.close_inspector()
			ui.refresh()
			return
		}
	}
	if key == 'cmd+w' || key == 'ctrl+w' {
		platform_hide_main_window()
	}
}

fn background_status_poller() {
	for {
		time.sleep(1500 * time.millisecond)
		app := get_app()
		if app.closing {
			break
		}
		ui.request_refresh()
	}
}

fn run_ui_self_test() ! {
	mut app := get_app()
	app.init()
	frame := ui.rect(0, 0, window_width, window_height)
	themes := ['light', 'dark']
	modes := [ModalKind.none_, .settings, .new_instance, .new_db, .bootstrap, .logs_help,
		.about, .updates]
	for theme in themes {
		app.config.theme = theme
		for mode in modes {
			match mode {
				.none_ {
					app.close_modal()
				}
				.settings {
					app.open_settings_modal(false)
					app.settings_draft.s3_api_enabled = true
					app.settings_draft.blob_store_backend = 's3'
					app.settings_draft.trust_local = false
				}
				.new_instance {
					app.open_settings_modal(true)
				}
				.new_db {
					app.open_new_db_modal()
				}
				.bootstrap {
					app.open_bootstrap_modal()
				}
				.logs_help {
					app.open_logs_modal()
				}
				.about {
					app.open_about_modal()
				}
				.updates {
					app.modal = .updates
					app.update_result = core.UpdateCheckResult{
						state:           .available
						current_version: core.app_version
						latest_version:  '0.2.0'
						download_url:    core.app_website_url
						release_notes:   'Test release notes'
						source:          'pollydb.com'
						message:         '发现新版本 v0.2.0'
					}
				}
			}
			p := app.palette()
			sb_width := app.effective_sidebar_width(frame.width)
			mut root_children := [
				build_sidebar(mut app, frame, sb_width),
				build_main_pane(mut app, frame, sb_width),
				build_sidebar_resizer(app, frame, sb_width),
			]
			root_children << build_inspector_sheet(app, frame)
			root_children << build_modal_overlay(mut app, frame)
			tree := ui.screen(p.main_bg, root_children)
			ui.validate_element_tree(tree) or {
				return error('theme=${theme} modal=${mode}: ${err}')
			}
		}
		// Validate inspector sheet (both branches & s3 tabs) in light & dark themes.
		app.close_modal()
		app.inspector.open = true
		app.inspector.db_name = 'demo_db'
		app.databases = [
			core.DatabaseInfo{
				id:              'demo-id'
				connection_name: 'demo_db'
				engine:          'pollytree'
				default_branch:  'main'
				state:           'open'
			},
		]
		app.inspector.branches = [
			core.BranchInfo{
				name:        'main'
				head_commit: 'abcdef1234567890'
				is_default:  true
				is_current:  true
			},
		]
		app.inspector.s3_files = [
			core.S3ObjectItem{
				full_key:      'branches/main/readme.md'
				display_key:   'readme.md'
				size:          2048
				size_label:    '2.0 KB'
				last_modified: '2026-12-20 12:00:00'
			},
		]
		for tab in ['branches', 's3'] {
			app.inspector.tab_state = ui.TabBarState{
				selected: tab
			}
			p := app.palette()
			sb_width := app.effective_sidebar_width(frame.width)
			mut root_children := [
				build_sidebar(mut app, frame, sb_width),
				build_main_pane(mut app, frame, sb_width),
				build_sidebar_resizer(app, frame, sb_width),
			]
			root_children << build_inspector_sheet(app, frame)
			tree := ui.screen(p.main_bg, root_children)
			ui.validate_element_tree(tree) or {
				return error('theme=${theme} inspector=${tab}: ${err}')
			}
			// Verify sheet body has non-zero hit-testable height and data tables keep persistent scrollbars.
			probe := inspector_sheet_config(app, frame, [], 1)
			sl := ui.sheet_layout(probe) or {
				return error('sheet_layout failed: ${err}')
			}
			if sl.body.height < 200 {
				return error('inspector sheet body height too small: ${sl.body.height}')
			}
			if tab == 'branches' {
				tc := inspector_tab_bar_config(app, sl.content_width)
				step := ui.tab_bar_update(tc, ui.tab_bar_tab_action('inspector-tabs', 's3')) or {
					return error('tab_bar_update failed to switch to s3')
				}
				if !step.selected || step.state.selected != 's3' {
					return error('tab_bar_update did not select s3')
				}
			}
		}
		app.inspector.open = false
	}
	println('pollyapp UI self-test passed (light & dark x 8 modals + 2 inspector tabs validated)')
}

fn main() {
	if '--self-test' in os.args {
		run_ui_self_test() or {
			eprintln('pollyapp self-test failed: ${err}')
			exit(1)
		}
		return
	}
	mut app := get_app()
	app.init()
	ui.on_key(handle_key)
	ui.on_scroll(handle_scroll)
	ui.on_window_ready(fn (handle voidptr) {
		mut a := get_app()
		platform_install_tray_window_hooks(handle, a.assets.win_icon_path)
		platform_apply_window_theme(a.config.theme)
		for inst in a.config.instances {
			if inst.auto_start {
				rt := a.manager.snapshot(inst.id, inst.pg_port)
				if rt.status == .stopped {
					a.start_instance(inst)
				}
			}
		}
		a.sync_tray_menu(true)
	})
	if ui.tray_supported() {
		ui.set_tray(app.build_tray_config())
	}
	spawn background_status_poller()
	ui.run_window(window_title, window_width, window_height, build_screen, handle_event)
	app.closing = true
	app.manager.stop_all()
}
