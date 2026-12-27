module main

import cmd.pollyapp.core
import ui

const status_bar_height = 28.0

fn header_height_for(inst core.InstanceConfig) f64 {
	return if inst.s3_api_enabled { 200.0 } else { 174.0 }
}

fn toolbar_button(p ThemePalette, id string, title string, frame ui.Rect, enabled bool, primary bool, radius f64) ui.Element {
	bg := if !enabled {
		p.btn_disabled_bg
	} else if primary {
		p.btn_primary_bg
	} else {
		p.btn_bg
	}
	border := if !enabled {
		p.btn_disabled_border
	} else if primary {
		p.btn_primary_bg
	} else {
		p.btn_border
	}
	fg := if !enabled {
		p.btn_disabled_text
	} else if primary {
		p.btn_primary_text
	} else {
		p.btn_text
	}
	mut el := ui.button(id, title, frame, ui.BoxStyle{
		bg:            bg
		radius:        radius
		border_color:  border
		border_left:   1
		border_top:    1
		border_right:  1
		border_bottom: 1
	}, ui.TextStyle{
		color: fg
		size:  13
		bold:  primary
		align: .center
	})
	el = ui.Element{
		...el
		enabled: enabled
	}
	return el
}

fn build_main_pane(mut app PollyApp, frame ui.Rect, sb_width f64) ui.Element {
	p := app.palette()
	x := sb_width
	w := if frame.width > sb_width + 200 { frame.width - sb_width } else { 200.0 }
	h := frame.height
	inst := app.current_instance()
	rt := app.current_runtime()
	hdr_h := header_height_for(inst)

	header := build_header(app, p, inst, rt, w, hdr_h)
	grid_h := if h > hdr_h + status_bar_height + 40 {
		h - hdr_h - status_bar_height
	} else {
		120.0
	}
	grid := build_database_grid(app, p, w, hdr_h, grid_h)
	footer := build_status_bar(app, p, w, h - status_bar_height)

	return ui.view('main-pane', ui.rect(x, 0, w, h), ui.BoxStyle{
		bg: p.main_bg
	}, [
		header,
		grid,
		footer,
	])
}

fn build_header(app &PollyApp, p ThemePalette, inst core.InstanceConfig, rt core.InstanceRuntime, width f64, hdr_h f64) ui.Element {
	dot_color := status_dot_color(p, rt.status)
	status_text := status_label_text(rt)
	mode_desc := if inst.trust_local { 'Trust Local' } else { 'Authenticated' }

	is_running := rt.status == .running
	is_starting := rt.status == .starting
	is_conflict := rt.status == .conflict
	can_start := !is_running && !is_starting
	// Allow stopping managed pollyd, external pollyd, or an orphaned pollyd holding this Meta lock.
	can_stop := is_running || is_starting || rt.last_error.contains('Meta 目录正被另一个 pollyd')
	can_connect := is_running && app.selected_db != ''

	ver_tag := if app.bins.pollyd_version != '' { ' · pollyd v${app.bins.pollyd_version}' } else { '' }
	pg_info := if is_conflict {
		'端口 ${inst.pg_port} 被 ${rt.conflict_process} 占用 · 请在 Server Settings 中更换端口'
	} else {
		'PG 127.0.0.1:${inst.pg_port}${ver_tag} · ${mode_desc}'
	}

	gh_text := if !inst.github_api_enabled {
		'GitHub REST: 已关闭'
	} else if is_running {
		'GitHub REST: http://${inst.http_addr}'
	} else {
		'GitHub REST: ${inst.http_addr} (待启动)'
	}
	s3_text := if !inst.s3_api_enabled {
		'S3 API: 已关闭'
	} else if is_running {
		'S3 API: http://${inst.s3_api_addr}'
	} else {
		'S3 API: ${inst.s3_api_addr} (待启动)'
	}

	btn_y := hdr_h - 42.0
	btn_h := 28.0
	compact := width < 620.0
	set_w := if compact { 96.0 } else { 126.0 }
	conn_w := if compact { 76.0 } else { 90.0 }
	insp_w := if compact { 78.0 } else { 92.0 }
	new_w := if compact { 68.0 } else { 82.0 }
	gap := if compact { 5.0 } else { 7.0 }
	stop_w := if compact { 52.0 } else { 62.0 }
	start_w := if compact { 52.0 } else { 62.0 }

	settings_btn := toolbar_button(p, 'btn-settings', if compact { 'Settings' } else { 'Server Settings...' },
		ui.rect(20, btn_y, set_w, btn_h), true, false, 6)
	conn_x := 20.0 + set_w + gap
	connect_btn := toolbar_button(p, 'btn-connect', 'Connect...', ui.rect(conn_x, btn_y,
		conn_w, btn_h), can_connect, false, 6)
	insp_x := conn_x + conn_w + gap
	can_inspect := app.selected_db != ''
	inspect_btn := ui.with_tooltip(toolbar_button(p, 'btn-inspect-db', '分支 / 文件',
		ui.rect(insp_x, btn_y, insp_w, btn_h), can_inspect, false, 6), '查看选中数据库的分支与 S3 文件列表')
	new_x := insp_x + insp_w + gap
	new_db_btn := toolbar_button(p, 'btn-new-db', '+ New DB', ui.rect(new_x, btn_y, new_w,
		btn_h), true, false, 6)
	help_x := new_x + new_w + gap
	help_btn := ui.with_tooltip(toolbar_button(p, 'btn-logs-help', '?', ui.rect(help_x,
		btn_y, 28, btn_h), true, false, 14), '查看日志、接口地址与连接命令')

	start_x := width - 20.0 - start_w
	stop_x := start_x - gap - stop_w
	stop_btn := toolbar_button(p, 'btn-stop', 'Stop', ui.rect(stop_x, btn_y, stop_w, btn_h),
		can_stop, can_stop, 6)
	start_btn := toolbar_button(p, 'btn-start', 'Start', ui.rect(start_x, btn_y, start_w,
		btn_h), can_start, can_start && !is_conflict, 6)

	pills_avail := if width > 170 { width - 140.0 } else { 240.0 }
	mut gh_w := pills_avail * 0.54
	if gh_w > 236.0 {
		gh_w = 236.0
	}
	if gh_w < 130.0 {
		gh_w = 130.0
	}
	mut s3_w := pills_avail - gh_w - 8.0
	if s3_w > 210.0 {
		s3_w = 210.0
	}
	if s3_w < 110.0 {
		s3_w = 110.0
	}

	gh_pill := ui.with_tooltip(ui.button('btn-pill-github', gh_text, ui.rect(20, 94, gh_w,
		22), ui.BoxStyle{
		bg:            if inst.github_api_enabled { p.pill_gh_bg } else { p.pill_off_bg }
		radius:        11
		border_color:  if inst.github_api_enabled { p.pill_gh_border } else { p.pill_off_border }
		border_left:   1
		border_top:    1
		border_right:  1
		border_bottom: 1
	}, ui.TextStyle{
		color: if inst.github_api_enabled { p.pill_gh_text } else { p.pill_off_text }
		size:  11
		align: .center
	}), if inst.github_api_enabled { '点击复制 GitHub RESTful 接口地址' } else { '点击打开 Server Settings 开启 GitHub RESTful 接口' })

	s3_pill := ui.with_tooltip(ui.button('btn-pill-s3', s3_text, ui.rect(28 + gh_w, 94,
		s3_w, 22), ui.BoxStyle{
		bg:            if inst.s3_api_enabled { p.pill_s3_bg } else { p.pill_off_bg }
		radius:        11
		border_color:  if inst.s3_api_enabled { p.pill_s3_border } else { p.pill_off_border }
		border_left:   1
		border_top:    1
		border_right:  1
		border_bottom: 1
	}, ui.TextStyle{
		color: if inst.s3_api_enabled { p.pill_s3_text } else { p.pill_off_text }
		size:  11
		align: .center
	}), if inst.s3_api_enabled { '点击复制 S3 接口地址' } else { '点击打开 Server Settings 开启 S3 兼容接口' })

	mut children := [
		ui.label('header-title', inst.name, ui.rect(20, 14, width - 140, 32), ui.TextStyle{
			color: p.title_text
			size:  24
			bold:  true
		}),
		ui.view('header-status-dot', ui.rect(22, 54, 12, 12), ui.BoxStyle{
			bg:     dot_color
			radius: 6
		}, []),
		ui.label('header-status-text', status_text, ui.rect(42, 50, width - 160, 20), ui.TextStyle{
			color: if is_conflict { p.error_text } else { p.body_text }
			size:  14
			bold:  is_conflict
		}),
		ui.label('header-meta-info', pg_info, ui.rect(22, 72, width - 140, 18), ui.TextStyle{
			color: if is_conflict { p.error_text } else { p.muted_text }
			size:  12
		}),
		gh_pill,
		s3_pill,
	]

	if inst.s3_api_enabled {
		blob_kind := if inst.effective_blob_store_backend() == 's3' { 'S3' } else { '本地目录' }
		blob_addr := inst.effective_blob_store_display()
		blob_text := 'Blob Store (${blob_kind}): ${blob_addr}'
		blob_w := if width > 180 { width - 140 } else { 300.0 }
		children << ui.with_tooltip(ui.button('btn-pill-blob', blob_text, ui.rect(20, 122,
			blob_w, 22), ui.BoxStyle{
			bg:            p.pill_blob_bg
			radius:        11
			border_color:  p.pill_blob_border
			border_left:   1
			border_top:    1
			border_right:  1
			border_bottom: 1
		}, ui.TextStyle{
			color: p.pill_blob_text
			size:  11
			align: .left
		}), '点击复制 Blob Store 地址（可在 Server Settings 切换本地目录或远端 S3）')
	}

	children << [
		settings_btn,
		connect_btn,
		inspect_btn,
		new_db_btn,
		help_btn,
		stop_btn,
		start_btn,
	]

	logo_path := app.assets.logo_for(p.is_dark)
	if logo_path != '' {
		children << ui.image('header-brand-logo', logo_path, ui.rect(width - 110, 12,
			92, 92))
	}

	return ui.view('main-header', ui.rect(0, 0, width, hdr_h), ui.BoxStyle{
		bg:            p.header_bg
		border_color:  p.header_border
		border_bottom: 1
	}, children)
}

fn build_database_grid(app &PollyApp, p ThemePalette, width f64, y f64, height f64) ui.Element {
	pad_x := 20.0
	pad_y := 16.0
	if app.database_loading && app.databases.len == 0 {
		return ui.label('db-loading', '正在加载数据库…', ui.rect(pad_x, y + pad_y, width - 2 * pad_x,
			24), ui.TextStyle{
			color: p.muted_text
			size:  12.5
		})
	}
	gap_x := 14.0
	gap_y := 14.0
	usable_w := if width > pad_x * 2 + 100 { width - pad_x * 2 } else { 110.0 }
	mut cols := int((usable_w + gap_x) / (122.0 + gap_x))
	if cols < 1 {
		cols = 1
	}
	mut card_w := (usable_w - gap_x * f64(cols - 1)) / f64(cols)
	if card_w > 164.0 {
		card_w = 164.0
	}
	card_h := 120.0

	mut items := []ui.Element{cap: app.databases.len}
	for idx, db in app.databases {
		col := idx % cols
		row := idx / cols
		cx := pad_x + f64(col) * (card_w + gap_x)
		cy := pad_y + f64(row) * (card_h + gap_y)
		selected := db.connection_name == app.selected_db
		card_bg := if selected { p.db_card_sel_bg } else { p.db_card_bg }
		icon_size := 56.0
		icon_x := (card_w - icon_size) / 2.0

		mut card_children := []ui.Element{}
		db_icon := app.assets.db_icon_for(p.is_dark, selected)
		if db_icon != '' {
			card_children << ui.image('db-icon-${idx}', db_icon, ui.rect(icon_x, 10,
				icon_size, icon_size))
		}
		card_children << ui.label('db-name-${idx}', db.connection_name, ui.rect(6, 70,
			card_w - 12, 32), ui.TextStyle{
			color: p.db_card_text
			size:  12.5
			align: .center
			lines: 2
		})
		badge := if db.is_system {
			'system'
		} else if db.engine != '' {
			db.engine
		} else {
			''
		}
		if badge != '' {
			card_children << ui.label('db-engine-${idx}', badge, ui.rect(6, 100, card_w - 12,
				16), ui.TextStyle{
				color: if selected { p.db_card_sel_sub } else { p.db_card_sub }
				size:  10.5
				align: .center
			})
		}

		mut card := ui.button_view('db-select:${db.connection_name}', ui.rect(cx, cy, card_w,
			card_h), ui.BoxStyle{
			bg:     card_bg
			radius: 8
		}, card_children)
		card = ui.Element{
			...card
			key: db.connection_name
		}
		items << card
	}

	if app.databases.len <= 1 {
		hint_y := pad_y + card_h + 18.0
		items << ui.label('db-empty-hint', '点击上方 "+ New DB" 可创建并注册新的 PollyDB 数据库',
			ui.rect(pad_x, hint_y, usable_w, 24), ui.TextStyle{
			color: p.muted_text
			size:  12.5
		})
	}

	return ui.scroll('db-grid-scroll', ui.rect(0, y, width, height), p.main_bg, items)
}

fn build_status_bar(app &PollyApp, p ThemePalette, width f64, y f64) ui.Element {
	msg_color := if app.status_is_err { p.error_text } else { p.muted_text }
	theme_btn_label := '主题: ${theme_mode_label(app.config.theme)}'
	return ui.view('status-bar', ui.rect(0, y, width, status_bar_height), ui.BoxStyle{
		bg:           p.status_bar_bg
		border_color: p.status_bar_border
		border_top:   1
	}, [
		ui.label('status-bar-text', app.status_banner, ui.rect(14, 4, width - 294, 20),
			ui.TextStyle{
			color: msg_color
			size:  11.5
		}),
		ui.with_tooltip(ui.button('btn-cycle-theme', theme_btn_label, ui.rect(width - 272,
			3, 96, 22), ui.BoxStyle{
			transparent: true
			radius:      4
		}, ui.TextStyle{
			color: p.muted_text
			size:  11.5
			align: .center
		}), '点击切换外观主题（跟随系统 / 浅色 / 深色）'),
		ui.button('btn-refresh-dbs', '刷新', ui.rect(width - 170, 3, 52, 22), ui.BoxStyle{
			transparent: true
			radius:      4
		}, ui.TextStyle{
			color: p.link_text
			size:  11.5
			align: .center
		}),
		ui.button('btn-open-logs-bar', '日志', ui.rect(width - 114, 3, 52, 22), ui.BoxStyle{
			transparent: true
			radius:      4
		}, ui.TextStyle{
			color: p.muted_text
			size:  11.5
			align: .center
		}),
		ui.button('btn-open-about', '关于', ui.rect(width - 58, 3, 48, 22), ui.BoxStyle{
			transparent: true
			radius:      4
		}, ui.TextStyle{
			color: p.muted_text
			size:  11.5
			align: .center
		}),
	])
}
