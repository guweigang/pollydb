module main

import cmd.pollyapp.core
import ui

fn build_modal_overlay(mut app PollyApp, frame ui.Rect) []ui.Element {
	if app.modal == .none_ {
		return []ui.Element{}
	}
	p := app.palette()
	w, h, content := match app.modal {
		.settings { build_settings_card(app, p, frame, false) }
		.new_instance { build_settings_card(app, p, frame, true) }
		.new_db { build_new_db_card(app, p, frame) }
		.bootstrap { build_bootstrap_card(app, p, frame) }
		.logs_help { build_logs_card(mut app, p, frame) }
		.about { build_about_card(app, p, frame) }
		.updates { build_updates_card(app, p, frame) }
		.none_ { 0.0, 0.0, ui.view('modal-empty', ui.rect(0, 0, 0, 0), ui.BoxStyle{ transparent: true }, []) }
	}
	host := ui.modal_view(
		id:                'app-modal'
		frame:             ui.rect(0, 0, frame.width, frame.height)
		open:              true
		auto_dismiss:      true
		dismiss_action_id: 'modal-backdrop'
		content_width:     w
		content_height:    h
		overlay_box:       ui.BoxStyle{
			bg:      0x000000
			opacity: if p.is_dark { 0.55 } else { 0.34 }
		}
		content_box:       ui.BoxStyle{
			transparent: true
		}
		content:           content
	) or { return []ui.Element{} }
	return [host]
}

fn modal_field_box(p ThemePalette) ui.BoxStyle {
	return ui.BoxStyle{
		bg:            p.input_bg
		radius:        6
		border_color:  p.input_border
		border_left:   1
		border_top:    1
		border_right:  1
		border_bottom: 1
	}
}

fn modal_label_style(p ThemePalette) ui.TextStyle {
	return ui.TextStyle{
		color: p.body_text
		size:  12
		bold:  true
	}
}

fn modal_sub_label_style(p ThemePalette) ui.TextStyle {
	return ui.TextStyle{
		color: p.muted_text
		size:  11.5
	}
}

fn modal_input_style(p ThemePalette) ui.TextStyle {
	return ui.TextStyle{
		color: p.input_text
		size:  13
	}
}

fn modal_card_box(p ThemePalette) ui.BoxStyle {
	return ui.BoxStyle{
		bg:            p.modal_bg
		radius:        10
		border_color:  p.modal_border
		border_left:   1
		border_top:    1
		border_right:  1
		border_bottom: 1
		shadow:        ui.BoxShadow{
			color:   0x000000
			opacity: if p.is_dark { 0.45 } else { 0.22 }
			blur:    22
			y:       6
		}
	}
}

fn modal_secondary_button(p ThemePalette, id string, frame ui.Rect, title string) ui.Element {
	return ui.button(id, title, frame, ui.BoxStyle{
		bg:            p.btn_bg
		radius:        6
		border_color:  p.btn_border
		border_left:   1
		border_top:    1
		border_right:  1
		border_bottom: 1
	}, ui.TextStyle{
		color: p.btn_text
		size:  12.5
		align: .center
	})
}

fn modal_primary_button(p ThemePalette, id string, frame ui.Rect, title string) ui.Element {
	return ui.button(id, title, frame, ui.BoxStyle{
		bg:     p.btn_primary_bg
		radius: 6
	}, ui.TextStyle{
		color: p.btn_primary_text
		size:  13
		bold:  true
		align: .center
	})
}

fn modal_choice_button(p ThemePalette, id string, title string, frame ui.Rect, active bool) ui.Element {
	return ui.button(id, title, frame, ui.BoxStyle{
		bg:            if active { p.chip_active_bg } else { p.btn_bg }
		radius:        6
		border_color:  if active { p.chip_active_border } else { p.btn_border }
		border_left:   1
		border_top:    1
		border_right:  1
		border_bottom: 1
	}, ui.TextStyle{
		color: if active { p.chip_active_text } else { p.btn_text }
		size:  12.5
		bold:  active
		align: .center
	})
}

fn modal_close_x_button(p ThemePalette, card_w f64) ui.Element {
	return ui.button('modal-close-x', '×', ui.rect(card_w - 40, 12, 28, 28), ui.BoxStyle{
		bg:     p.modal_close_bg
		radius: 14
	}, ui.TextStyle{
		color: p.body_text
		size:  17
		bold:  true
		align: .center
	})
}

fn clamp_modal_size(frame ui.Rect, pref_w f64, pref_h f64) (f64, f64) {
	max_w := if frame.width > 40 { frame.width - 36 } else { frame.width }
	max_h := if frame.height > 40 { frame.height - 36 } else { frame.height }
	w := if pref_w < max_w { pref_w } else { max_w }
	h := if pref_h < max_h { pref_h } else { max_h }
	return w, h
}

fn build_settings_card(app &PollyApp, p ThemePalette, frame ui.Rect, is_new bool) (f64, f64, ui.Element) {
	w, h := clamp_modal_size(frame, 590, 520)
	d := app.settings_draft
	title := if is_new { '新建服务器实例' } else { 'Server Settings' }
	save_label := if is_new { '创建实例' } else { '保存设置' }
	header_h := 50.0
	footer_h := 56.0
	body_h := if h > header_h + footer_h + 60 { h - header_h - footer_h } else { 120.0 }
	inner_w := w - 40.0
	half_w := (inner_w - 12.0) / 2.0

	mut body := []ui.Element{}
	mut y := 10.0

	// Section 1: Basic
	body << ui.label('set-lbl-name', '实例名称', ui.rect(20, y, half_w, 18), modal_label_style(p))
	body << ui.label('set-lbl-port', 'PostgreSQL 端口', ui.rect(32 + half_w, y, half_w, 18),
		modal_label_style(p))
	y += 20
	body << ui.text_field_with_change('set-name', 'PollyDB Local', d.name, ui.rect(20, y,
		half_w, 30), modal_field_box(p), modal_input_style(p), 0)
	body << ui.text_field_with_change('set-pg-port', '5433', d.pg_port, ui.rect(32 + half_w,
		y, half_w, 30), modal_field_box(p), modal_input_style(p), 0)
	y += 42

	// Section 2: GitHub RESTful API (PollyLink HTTP)
	body << ui.checkbox('set-github-enabled', '启用 GitHub RESTful 接口（PollyLink HTTP API）',
		d.github_api_enabled, ui.rect(20, y, inner_w, 24), ui.TextStyle{
		color: p.title_text
		size:  13
		bold:  true
	})
	y += 26
	body << ui.label('set-lbl-http', 'GitHub RESTful 监听地址', ui.rect(20, y, inner_w, 16),
		modal_sub_label_style(p))
	y += 18
	mut http_field := ui.text_field_with_change('set-http-addr', '127.0.0.1:19191', d.http_addr,
		ui.rect(20, y, inner_w, 30), modal_field_box(p), modal_input_style(p), 0)
	http_field = ui.Element{
		...http_field
		enabled: d.github_api_enabled
	}
	body << http_field
	y += 42

	// Section 3: S3 Compatible API + Blob Store
	body << ui.checkbox('set-s3-enabled', '启用 S3 兼容接口（需认证模式，自动托管 [s3_api] 与 [blob_store]）',
		d.s3_api_enabled, ui.rect(20, y, inner_w, 24), ui.TextStyle{
		color: p.title_text
		size:  13
		bold:  true
	})
	y += 26
	if d.s3_api_enabled {
		body << ui.label('set-lbl-s3-addr', 'S3 监听地址', ui.rect(20, y, half_w, 16),
			modal_sub_label_style(p))
		body << ui.label('set-lbl-s3-region', 'S3 Region', ui.rect(32 + half_w, y, half_w,
			16), modal_sub_label_style(p))
		y += 18
		body << ui.text_field_with_change('set-s3-addr', '127.0.0.1:19000', d.s3_api_addr,
			ui.rect(20, y, half_w, 30), modal_field_box(p), modal_input_style(p), 0)
		body << ui.text_field_with_change('set-s3-region', 'us-east-1', d.s3_api_region,
			ui.rect(32 + half_w, y, half_w, 30), modal_field_box(p), modal_input_style(p), 0)
		y += 36

		body << ui.label('set-lbl-s3-ak', 'S3 Access Key ID', ui.rect(20, y, half_w, 16),
			modal_sub_label_style(p))
		body << ui.label('set-lbl-s3-sk', 'S3 Secret Access Key', ui.rect(32 + half_w, y,
			half_w, 16), modal_sub_label_style(p))
		y += 18
		body << ui.text_field_with_change('set-s3-ak', 'polly', d.s3_api_access_key, ui.rect(20,
			y, half_w, 30), modal_field_box(p), modal_input_style(p), 0)
		body << ui.text_field_with_change('set-s3-sk', '自动生成密钥', d.s3_api_secret_key,
			ui.rect(32 + half_w, y, half_w, 30), modal_field_box(p), modal_input_style(p), 0)
		y += 40

		// Blob Store backend & address
		is_blob_s3 := d.blob_store_backend == 's3'
		body << ui.label('set-lbl-blob', 'Blob Store 存储后端', ui.rect(20, y, inner_w, 18),
			modal_label_style(p))
		y += 22
		body << modal_choice_button(p, 'set-blob-local', '本地目录（默认）', ui.rect(20, y,
			160, 28), !is_blob_s3)
		body << modal_choice_button(p, 'set-blob-s3', '远端 S3（另一个 S3）', ui.rect(190,
			y, 176, 28), is_blob_s3)
		y += 34

		if !is_blob_s3 {
			local_dir := if d.data_dir.trim_space() != '' {
				d.data_dir.trim_space()
			} else {
				core.default_data_dir(d.editing_id)
			}
			body << ui.label('set-blob-local-path', '本地 Blob 存储位置: ${local_dir}（各数据库仓库 .pollydb/ 内）',
				ui.rect(20, y, inner_w, 22), modal_sub_label_style(p))
			y += 28
		} else {
			body << ui.label('set-lbl-blob-uri', '远端 S3 URI（必填，如 s3://bucket/prefix）',
				ui.rect(20, y, half_w, 16), modal_sub_label_style(p))
			body << ui.label('set-lbl-blob-ep', 'S3 Endpoint（可选，如 MinIO / R2）', ui.rect(32 + half_w,
				y, half_w, 16), modal_sub_label_style(p))
			y += 18
			body << ui.text_field_with_change('set-blob-uri', 's3://my-bucket/polly-blobs',
				d.blob_store_uri, ui.rect(20, y, half_w, 30), modal_field_box(p), modal_input_style(p),
				0)
			body << ui.text_field_with_change('set-blob-ep', 'http://127.0.0.1:9000',
				d.blob_store_endpoint, ui.rect(32 + half_w, y, half_w, 30), modal_field_box(p),
				modal_input_style(p), 0)
			y += 36

			body << ui.label('set-lbl-blob-region', 'Blob S3 Region', ui.rect(20, y, half_w,
				16), modal_sub_label_style(p))
			body << ui.label('set-lbl-blob-cache', '本地缓存目录（留空自动生成）', ui.rect(32 + half_w,
				y, half_w, 16), modal_sub_label_style(p))
			y += 18
			body << ui.text_field_with_change('set-blob-region', 'us-east-1', d.blob_store_region,
				ui.rect(20, y, half_w, 30), modal_field_box(p), modal_input_style(p), 0)
			body << ui.text_field_with_change('set-blob-cache', '自动使用实例 blob_cache 目录',
				d.blob_store_cache_dir, ui.rect(32 + half_w, y, half_w, 30), modal_field_box(p),
				modal_input_style(p), 0)
			y += 38
		}
	} else {
		y += 6
	}

	// Section 4: Auth mode
	body << ui.checkbox('set-trust-local', '启用本地免密模式 (--trust-local)', d.trust_local,
		ui.rect(20, y, 250, 24), ui.TextStyle{
		color: p.title_text
		size:  13
	})
	if !d.trust_local {
		body << ui.text_field_with_change('set-db-user', '管理员用户名', d.db_user, ui.rect(276,
			y - 2, 160, 28), modal_field_box(p), modal_input_style(p), 0)
		body << modal_secondary_button(p, 'btn-open-bootstrap-from-settings', ui.rect(w - 114,
			y - 2, 94, 28), '初始化账号')
	}
	y += 38

	// Section 5: Appearance theme selector
	body << ui.label('set-lbl-theme', '界面主题', ui.rect(20, y, inner_w, 18), modal_label_style(p))
	y += 22
	body << modal_choice_button(p, 'theme-system', '跟随系统', ui.rect(20, y, 100, 28),
		app.config.theme == 'system')
	body << modal_choice_button(p, 'theme-light', '浅色模式', ui.rect(128, y, 100, 28),
		app.config.theme == 'light')
	body << modal_choice_button(p, 'theme-dark', '深色模式', ui.rect(236, y, 100, 28),
		app.config.theme == 'dark')
	y += 38

	// Section 6: Directories & external TOML
	body << ui.label('set-lbl-meta', 'Meta 目录 (POLLYTREE_META_DIR)', ui.rect(20, y, inner_w,
		18), modal_label_style(p))
	y += 20
	body << ui.text_field_with_change('set-meta-dir', '留空使用默认系统 Meta 目录', d.meta_dir,
		ui.rect(20, y, inner_w, 30), modal_field_box(p), modal_input_style(p), 0)
	y += 38

	body << ui.label('set-lbl-data', '默认数据库存放目录', ui.rect(20, y, inner_w, 18),
		modal_label_style(p))
	y += 20
	body << ui.text_field_with_change('set-data-dir', '新建本地数据库时的默认目录', d.data_dir,
		ui.rect(20, y, inner_w, 30), modal_field_box(p), modal_input_style(p), 0)
	y += 38

	body << ui.label('set-lbl-cfg', '外部 pollyd 配置文件（可选 TOML，留空自动托管）',
		ui.rect(20, y, inner_w, 18), modal_label_style(p))
	y += 20
	body << ui.text_field_with_change('set-config-path', '留空表示由管理端自动配置端口与接口',
		d.config_path, ui.rect(20, y, inner_w, 30), modal_field_box(p), modal_input_style(p),
		0)
	y += 38

	// Section 7: Bundled binaries info + optional override
	bin_note := if app.bins.pollyd_bundled && app.bins.polly_bundled {
		'当前使用应用内置 pollyd 与 polly（留空即可，填路径可覆盖）'
	} else {
		'自定义二进制路径（留空自动探测应用内置 / build / PATH）'
	}
	body << ui.label('set-lbl-bins', bin_note, ui.rect(20, y, inner_w, 16), modal_sub_label_style(p))
	y += 20
	body << ui.text_field_with_change('set-pollyd-path', 'pollyd 路径（留空用内置）', d.pollyd_path,
		ui.rect(20, y, half_w, 28), modal_field_box(p), modal_input_style(p), 0)
	body << ui.text_field_with_change('set-polly-path', 'polly 路径（留空用内置）', d.polly_path,
		ui.rect(32 + half_w, y, half_w, 28), modal_field_box(p), modal_input_style(p), 0)
	y += 42

	body << ui.view('set-scroll-spacer', ui.rect(0, y, 10, 12), ui.BoxStyle{ transparent: true },
		[])

	header := ui.view('set-header', ui.rect(0, 0, w, header_h), ui.BoxStyle{
		bg:            p.modal_bg
		radius:        10
		border_color:  p.header_border
		border_bottom: 1
	}, [
		ui.label('set-title', title, ui.rect(20, 12, w - 70, 26), ui.TextStyle{
			color: p.title_text
			size:  17
			bold:  true
		}),
		modal_close_x_button(p, w),
	])

	scroll_body := ui.scroll('set-scroll', ui.rect(0, header_h, w, body_h), p.modal_bg, body)

	mut footer_children := []ui.Element{}
	if d.error_msg != '' {
		footer_children << ui.label('set-error', d.error_msg, ui.rect(20, 12, w - 216, 32),
			ui.TextStyle{
			color: p.error_text
			size:  11.5
			lines: 2
		})
	}
	footer_children << modal_secondary_button(p, 'modal-cancel', ui.rect(w - 188, 13, 76,
		30), '取消')
	footer_children << modal_primary_button(p, 'btn-settings-save', ui.rect(w - 104, 13,
		84, 30), save_label)

	footer := ui.view('set-footer', ui.rect(0, h - footer_h, w, footer_h), ui.BoxStyle{
		bg:           p.modal_footer_bg
		radius:       10
		border_color: p.header_border
		border_top:   1
	}, footer_children)

	return w, h, ui.view('modal-settings-card', ui.rect(0, 0, w, h), modal_card_box(p), [
		header,
		scroll_body,
		footer,
	])
}

fn build_new_db_card(app &PollyApp, p ThemePalette, frame ui.Rect) (f64, f64, ui.Element) {
	w, h := clamp_modal_size(frame, 470, 300)
	d := app.new_db_draft
	inst := app.current_instance()
	preview_name := if d.name.trim_space() != '' { d.name.trim_space() } else { 'my_database' }
	preview_path := core.resolve_new_database_path(inst, preview_name, d.engine, d.custom_path)

	is_tree := d.engine != 'file'
	mut children := [
		ui.label('newdb-title', '新建 / 注册本地数据库', ui.rect(20, 14, w - 70, 26), ui.TextStyle{
			color: p.title_text
			size:  17
			bold:  true
		}),
		modal_close_x_button(p, w),
		ui.label('newdb-lbl-name', '数据库名称', ui.rect(20, 52, w - 40, 18), modal_label_style(p)),
		ui.text_field_with_change_and_submit('newdb-name', 'btn-newdb-create', '例如: app_dev',
			d.name, ui.rect(20, 72, w - 40, 30), modal_field_box(p), modal_input_style(p), 0),
		ui.label('newdb-lbl-engine', '存储引擎', ui.rect(20, 110, w - 40, 18), modal_label_style(p)),
		modal_choice_button(p, 'newdb-engine-pollytree', 'PollyTree 目录仓库', ui.rect(20,
			130, 180, 28), is_tree),
		modal_choice_button(p, 'newdb-engine-file', '单文件 (.pollydb)', ui.rect(210, 130,
			160, 28), !is_tree),
		ui.label('newdb-lbl-path', '路径（留空默认保存在数据目录；填已有路径可直接注册）',
			ui.rect(20, 168, w - 40, 18), modal_label_style(p)),
		ui.text_field_with_change('newdb-path', preview_path, d.custom_path, ui.rect(20, 188,
			w - 40, 30), modal_field_box(p), modal_input_style(p), 0),
	]

	if d.error_msg != '' {
		children << ui.label('newdb-error', d.error_msg, ui.rect(20, h - 48, w - 220, 28),
			ui.TextStyle{
			color: p.error_text
			size:  11.5
			lines: 2
		})
	}

	children << modal_secondary_button(p, 'modal-cancel', ui.rect(w - 196, h - 44, 76, 30),
		'取消')
	children << modal_primary_button(p, 'btn-newdb-create', ui.rect(w - 112, h - 44, 92,
		30), '创建并注册')

	return w, h, ui.view('modal-newdb-card', ui.rect(0, 0, w, h), modal_card_box(p), children)
}

fn build_bootstrap_card(app &PollyApp, p ThemePalette, frame ui.Rect) (f64, f64, ui.Element) {
	w, h := clamp_modal_size(frame, 470, 306)
	b := app.bootstrap
	mut children := [
		ui.label('boot-title', '首次启动引导（初始化 PollyHub）', ui.rect(20, 14, w - 70,
			26), ui.TextStyle{
			color: p.title_text
			size:  17
			bold:  true
		}),
		modal_close_x_button(p, w),
		ui.label('boot-desc', '该实例的 Meta 尚未初始化管理员账号。你可以设置系统管理员密码，或切换为本地免密模式 (--trust-local) 启动。',
			ui.rect(20, 48, w - 40, 38), ui.TextStyle{
			color: p.muted_text
			size:  12.5
			lines: 2
		}),
		ui.label('boot-lbl-user', '管理员用户名', ui.rect(20, 96, w - 40, 18), modal_label_style(p)),
		ui.text_field_with_change('boot-user', 'admin', b.username, ui.rect(20, 116, w - 40,
			30), modal_field_box(p), modal_input_style(p), 0),
		ui.label('boot-lbl-pass', '管理员密码', ui.rect(20, 154, w - 40, 18), modal_label_style(p)),
		ui.with_secure_entry(ui.text_field_with_change_and_submit('boot-pass',
			'btn-bootstrap-submit', '输入密码', b.password, ui.rect(20, 174, w - 40, 30),
			modal_field_box(p), modal_input_style(p), 0)),
	]

	if b.error_msg != '' {
		children << ui.label('boot-error', b.error_msg, ui.rect(20, 212, w - 40, 22),
			ui.TextStyle{
			color: p.error_text
			size:  12
		})
	}

	children << modal_secondary_button(p, 'modal-cancel', ui.rect(20, h - 44, 68, 30), '取消')
	children << modal_secondary_button(p, 'btn-bootstrap-trust-local', ui.rect(w - 270,
		h - 44, 122, 30), '改用免密并启动')
	children << modal_primary_button(p, 'btn-bootstrap-submit', ui.rect(w - 140, h - 44,
		120, 30), '初始化并启动')

	return w, h, ui.view('modal-bootstrap-card', ui.rect(0, 0, w, h), modal_card_box(p),
		children)
}

fn modal_mono_font() string {
	$if windows {
		return 'Consolas'
	} $else {
		return 'Menlo'
	}
}

fn build_logs_card(mut app PollyApp, p ThemePalette, frame ui.Rect) (f64, f64, ui.Element) {
	w, h := clamp_modal_size(frame, 650, 496)
	inst := app.current_instance()
	rt := app.current_runtime()
	db_name := if app.selected_db != '' { app.selected_db } else { 'postgres' }
	psql_cmd := core.build_psql_command(app.bins.psql, inst, db_name)
	uri := core.build_connection_uri(inst, db_name)
	gh_line := if inst.github_api_enabled {
		'GitHub REST: http://${inst.http_addr}'
	} else {
		'GitHub REST: 已关闭'
	}
	s3_line := if inst.s3_api_enabled {
		'S3 API: http://${inst.s3_api_addr} (AK=${inst.s3_api_access_key}, user=${inst.effective_s3_user()})'
	} else {
		'S3 API: 已关闭'
	}
	blob_kind := if inst.effective_blob_store_backend() == 's3' { 'S3' } else { '本地目录' }
	blob_line := if inst.s3_api_enabled {
		'Blob Store (${blob_kind}): ${inst.effective_blob_store_display()}'
	} else {
		'Blob Store: 本地仓库目录（开启 S3 API 后可配置远端 S3）'
	}
	bin_tag := if app.bins.pollyd_bundled { '内置' } else { '外部' }
	pollyd_ver := if app.bins.pollyd_version != '' { ' v${app.bins.pollyd_version}' } else { '' }
	log_text := if rt.log_lines.len > 0 {
		rt.log_lines.join('\n')
	} else {
		'暂无运行日志。\n日志文件: ${rt.log_path}\npollyd${pollyd_ver} (${bin_tag}): ${app.bins.pollyd}\npolly: ${app.bins.polly}\n启动参数: pollyd ${core.build_pollyd_args(inst).join(' ')}'
	}

	mut log_area := ui.text_area('logs-textarea', log_text, ui.rect(20, 224, w - 40, h - 282),
		ui.BoxStyle{
		bg:            p.log_bg
		radius:        6
		border_color:  p.input_border
		border_left:   1
		border_top:    1
		border_right:  1
		border_bottom: 1
	}, ui.TextStyle{
		color:       p.log_text
		size:        12
		font_family: modal_mono_font()
		lines:       0
	})
	log_area = ui.Element{
		...log_area
		readonly: true
	}

	return w, h, ui.view('modal-logs-card', ui.rect(0, 0, w, h), modal_card_box(p), [
		ui.label('logs-title', '${inst.name} · 日志与接口信息', ui.rect(20, 14, w - 70, 26),
			ui.TextStyle{
			color: p.title_text
			size:  17
			bold:  true
		}),
		modal_close_x_button(p, w),
		ui.label('logs-meta-path', 'Meta 目录: ${inst.effective_meta_dir()}', ui.rect(20, 44,
			w - 40, 18), ui.TextStyle{
			color: p.muted_text
			size:  11.5
		}),
		ui.label('logs-uri', 'PostgreSQL: ${uri}', ui.rect(20, 66, w - 130, 20), ui.TextStyle{
			color:       p.body_text
			size:        12
			font_family: modal_mono_font()
		}),
		modal_secondary_button(p, 'btn-copy-uri', ui.rect(w - 102, 63, 82, 24), '复制 URI'),
		ui.label('logs-psql', '终端命令: ${psql_cmd}', ui.rect(20, 92, w - 130, 20), ui.TextStyle{
			color:       p.body_text
			size:        12
			font_family: modal_mono_font()
		}),
		modal_secondary_button(p, 'btn-copy-psql', ui.rect(w - 102, 89, 82, 24), '复制命令'),
		ui.label('logs-github', gh_line, ui.rect(20, 118, w - 130, 20), ui.TextStyle{
			color:       p.pill_gh_text
			size:        12
			font_family: modal_mono_font()
		}),
		modal_secondary_button(p, 'btn-copy-github', ui.rect(w - 102, 115, 82, 24), '复制地址'),
		ui.label('logs-s3', s3_line, ui.rect(20, 144, w - 130, 20), ui.TextStyle{
			color:       p.pill_s3_text
			size:        12
			font_family: modal_mono_font()
		}),
		modal_secondary_button(p, 'btn-copy-s3', ui.rect(w - 102, 141, 82, 24), '复制 S3'),
		ui.label('logs-blob', blob_line, ui.rect(20, 170, w - 130, 20), ui.TextStyle{
			color:       p.pill_blob_text
			size:        12
			font_family: modal_mono_font()
		}),
		modal_secondary_button(p, 'btn-copy-blob', ui.rect(w - 102, 167, 82, 24), '复制 Blob'),
		ui.label('logs-section', 'pollyd 运行日志', ui.rect(20, 200, w - 40, 18), modal_label_style(p)),
		log_area,
		modal_secondary_button(p, 'btn-clear-logs', ui.rect(20, h - 44, 84, 30), '清空日志'),
		modal_secondary_button(p, 'btn-copy-logs', ui.rect(112, h - 44, 84, 30), '复制日志'),
		modal_primary_button(p, 'modal-cancel', ui.rect(w - 96, h - 44, 76, 30), '关闭'),
	])
}

fn build_about_card(app &PollyApp, p ThemePalette, frame ui.Rect) (f64, f64, ui.Element) {
	w, h := clamp_modal_size(frame, 410, 344)
	logo_size := 86.0
	logo_path := app.assets.logo_for(p.is_dark)
	runtime_tag := if app.bins.pollyd_bundled && app.bins.polly_bundled {
		'内置'
	} else {
		'外部'
	}
	pollyd_ver_text := if app.bins.pollyd_version != '' {
		'pollyd v${app.bins.pollyd_version}（${runtime_tag}）'
	} else {
		'pollyd 未检测到'
	}

	mut children := []ui.Element{}
	children << modal_close_x_button(p, w)
	if logo_path != '' {
		children << ui.image('about-logo', logo_path, ui.rect((w - logo_size) / 2.0, 24,
			logo_size, logo_size))
	}
	children << ui.label('about-name', 'PollyDB', ui.rect(20, 118, w - 40, 30), ui.TextStyle{
		color: p.title_text
		size:  22
		bold:  true
		align: .center
	})
	children << ui.label('about-version', 'App v${core.app_version} · ${pollyd_ver_text}',
		ui.rect(20, 150, w - 40, 20), ui.TextStyle{
		color: p.muted_text
		size:  13
		align: .center
	})
	children << ui.label('about-desc', 'Versioned typed database desktop manager', ui.rect(20,
		174, w - 40, 18), ui.TextStyle{
		color: p.muted_text
		size:  12
		align: .center
	})
	children << ui.with_tooltip(ui.button('btn-open-pollydb-site', '官网: pollydb.com',
		ui.rect((w - 170) / 2.0, 204, 170, 28), ui.BoxStyle{
		bg:            p.pill_gh_bg
		radius:        14
		border_color:  p.pill_gh_border
		border_left:   1
		border_top:    1
		border_right:  1
		border_bottom: 1
	}, ui.TextStyle{
		color: p.pill_gh_text
		size:  12.5
		bold:  true
		align: .center
	}), '在浏览器中打开 https://pollydb.com')

	children << ui.with_tooltip(ui.button('btn-open-bullsoft-site', core.app_copyright,
		ui.rect(20, 242, w - 40, 24), ui.BoxStyle{
		transparent: true
	}, ui.TextStyle{
		color: p.muted_text
		size:  12
		align: .center
	}), '访问 Bullsoft.org')

	children << modal_secondary_button(p, 'btn-about-check-updates', ui.rect(20, h - 46,
		116, 30), '检查更新...')
	children << modal_primary_button(p, 'modal-cancel', ui.rect(w - 96, h - 46, 76, 30),
		'关闭')

	return w, h, ui.view('modal-about-card', ui.rect(0, 0, w, h), modal_card_box(p), children)
}

fn build_updates_card(app &PollyApp, p ThemePalette, frame ui.Rect) (f64, f64, ui.Element) {
	res := app.update_result
	has_notes := res.release_notes.trim_space() != '' && res.state == .available
	pref_h := if has_notes { 340.0 } else { 246.0 }
	w, h := clamp_modal_size(frame, 460, pref_h)

	status_color := match res.state {
		.available { p.status_running }
		.up_to_date { p.pill_gh_text }
		.error { p.error_text }
		else { p.body_text }
	}
	headline := match res.state {
		.checking { '正在检查更新...' }
		.available { '发现新版本 v${res.latest_version}' }
		.up_to_date { '当前已是最新版本' }
		.error { '检查更新失败' }
		.idle { '检查更新' }
	}
	detail := if res.message != '' {
		res.message
	} else {
		'当前版本: v${core.app_version}'
	}

	mut children := [
		ui.label('upd-title', '检查更新', ui.rect(20, 14, w - 70, 26), ui.TextStyle{
			color: p.title_text
			size:  17
			bold:  true
		}),
		modal_close_x_button(p, w),
		ui.label('upd-current', '当前版本: v${core.app_version}', ui.rect(20, 50, w - 40,
			18), ui.TextStyle{
			color: p.muted_text
			size:  12
		}),
		ui.label('upd-headline', headline, ui.rect(20, 76, w - 40, 26), ui.TextStyle{
			color: status_color
			size:  16
			bold:  true
		}),
		ui.label('upd-detail', detail, ui.rect(20, 106, w - 40, 42), ui.TextStyle{
			color: p.body_text
			size:  12.5
			lines: 2
		}),
	]

	if res.source != '' && res.state != .checking {
		children << ui.label('upd-source', '更新源: ${res.source}', ui.rect(20, 152, w - 40,
			18), ui.TextStyle{
			color: p.muted_text
			size:  11.5
		})
	}

	if has_notes {
		mut notes_area := ui.text_area('upd-notes', res.release_notes, ui.rect(20, 176,
			w - 40, h - 234), ui.BoxStyle{
			bg:            p.log_bg
			radius:        6
			border_color:  p.input_border
			border_left:   1
			border_top:    1
			border_right:  1
			border_bottom: 1
		}, ui.TextStyle{
			color:       p.log_text
			size:        12
			font_family: modal_mono_font()
			lines:       0
		})
		notes_area = ui.Element{
			...notes_area
			readonly: true
		}
		children << notes_area
	}

	is_checking := res.state == .checking
	mut recheck_btn := modal_secondary_button(p, 'btn-recheck-updates', ui.rect(20, h - 46,
		92, 30), if is_checking { '检查中...' } else { '重新检查' })
	recheck_btn = ui.Element{
		...recheck_btn
		enabled: !is_checking
	}
	children << recheck_btn

	if res.state == .available {
		children << modal_secondary_button(p, 'modal-cancel', ui.rect(w - 196, h - 46,
			76, 30), '稍后')
		children << modal_primary_button(p, 'btn-open-update-download', ui.rect(w - 112,
			h - 46, 92, 30), '前往下载')
	} else {
		children << modal_secondary_button(p, 'btn-open-pollydb-site', ui.rect(w - 222,
			h - 46, 118, 30), '访问 pollydb.com')
		children << modal_primary_button(p, 'modal-cancel', ui.rect(w - 96, h - 46, 76,
			30), '关闭')
	}

	return w, h, ui.view('modal-updates-card', ui.rect(0, 0, w, h), modal_card_box(p),
		children)
}
