module main

import cmd.pollyapp.core
import ui

fn inspector_ui_theme(p ThemePalette) ui.ComponentTheme {
	return ui.ComponentTheme{
		background:         p.main_bg
		foreground:         p.title_text
		muted:              if p.is_dark { u32(0x2a2a2e) } else { u32(0xf3f4f6) }
		muted_foreground:   p.muted_text
		border:             p.sidebar_border
		primary:            p.btn_primary_bg
		primary_foreground: p.btn_primary_text
		success:            p.status_running
		success_foreground: 0xffffff
		warning:            p.status_starting
		warning_foreground: 0x111827
		danger:             p.status_error
		danger_foreground:  0xffffff
	}
}

fn inspector_sheet_config(app &PollyApp, frame ui.Rect, body_children []ui.Element, content_height f64) ui.SheetConfig {
	p := app.palette()
	db := app.inspected_database()
	desc := if db.is_system {
		'系统维护库 (postgres) · 不含分支与 S3 对象'
	} else if db.engine == 'pollytree' {
		branch_tag := if app.inspector.active_branch != '' {
			app.inspector.active_branch
		} else {
			db.default_branch
		}
		'pollytree · 当前分支: ${branch_tag}'
	} else {
		'${db.engine} · 单文件数据库'
	}
	return ui.SheetConfig{
		id:                'db-inspector-sheet'
		frame:             ui.rect(0, 0, frame.width, frame.height)
		open:              app.inspector.open
		side:              .right
		panel_size:        app.inspector.width
		min_size:          420
		resizable:         true
		title:             if db.connection_name != '' { db.connection_name } else { '数据库详情' }
		description:       desc
		children:          body_children
		content_height:    content_height
		close_button:      true
		close_on_backdrop: true
		close_on_escape:   true
		backdrop:          .dim
		theme:             inspector_ui_theme(p)
	}
}

fn inspector_tab_bar_config(app &PollyApp, body_w f64) ui.TabBarConfig {
	p := app.palette()
	tab_h := ui.tab_bar_height(.segmented, .medium)
	return ui.TabBarConfig{
		id:      'inspector-tabs'
		frame:   ui.rect(0, 0, body_w, tab_h)
		items:   [
			ui.tab_bar_item('branches', '分支 (${app.inspector.branches.len})'),
			ui.tab_bar_item('s3', 'S3 文件 (${app.inspector.s3_files.len})'),
		]
		state:   app.inspector.tab_state
		variant: .segmented
		fill:    true
		size:    .medium
		theme:   inspector_ui_theme(p)
	}
}

fn inspector_branches_table_config(app &PollyApp, frame ui.Rect) ui.DataTableConfig {
	p := app.palette()
	branches := app.inspector.branches
	sel_row := app.inspector.selected_branch_row
	return ui.DataTableConfig{
		id:              'inspector-branches-table'
		frame:           frame
		columns:         [
			ui.TableColumn{
				key:      'name'
				title:    '分支名'
				width:    180
				sortable: true
			},
			ui.TableColumn{
				key:   'status'
				title: '状态'
				width: 110
			},
			ui.TableColumn{
				key:   'commit'
				title: 'Head Commit'
				flex:  1
			},
		]
		row_count:       branches.len
		row:             fn [branches, sel_row, p] (index int) ui.TableRow {
			b := branches[index]
			status := if b.is_current && b.is_default {
				'当前 · 默认'
			} else if b.is_current {
				'当前'
			} else if b.is_default {
				'默认'
			} else {
				'-'
			}
			return ui.TableRow{
				key:      b.name
				selected: index == sel_row
				cells:    [
					ui.TableCell{
						text: b.name
						bold: b.is_current
					},
					ui.TableCell{
						text:  status
						color: if b.is_current { p.status_running } else { ?u32(none) }
					},
					ui.TableCell{
						text: core.short_commit(b.head_commit)
					},
				]
			}
		}
		scroll_x:        ui.scroll_horizontal_offset(ui.data_table_body_id('inspector-branches-table'))
		scroll_y:        ui.scroll_offset(ui.data_table_body_id('inspector-branches-table'))
		selection:       .single
		active_row:      sel_row
		sort_column:     app.inspector.branch_sort_col
		sort_direction:  app.inspector.branch_sort_dir
		hovered_row:     app.inspector.branch_hover_row
		loading:         app.inspector.branches_loading
		striped:         true
		bordered:        true
		column_dividers: true
		empty_text:      if app.inspector.branches_err != '' {
			app.inspector.branches_err
		} else {
			'暂无分支记录'
		}
		size:            .small
		theme:           inspector_ui_theme(p)
	}
}

fn inspector_history_table_config(app &PollyApp, frame ui.Rect) ui.DataTableConfig {
	p := app.palette()
	history := app.inspector.history
	return ui.DataTableConfig{
		id:              'inspector-history-table'
		frame:           frame
		columns:         [
			ui.TableColumn{
				key:   'time'
				title: '时间'
				width: 146
			},
			ui.TableColumn{
				key:   'branch'
				title: '分支'
				width: 96
			},
			ui.TableColumn{
				key:   'op'
				title: '操作'
				width: 96
			},
			ui.TableColumn{
				key:   'commit'
				title: 'Commit'
				flex:  1
			},
		]
		row_count:       history.len
		row:             fn [history] (index int) ui.TableRow {
			ev := history[index]
			return ui.TableRow{
				key:   if ev.id != '' { ev.id } else { 'h-${index}' }
				cells: [
					ui.TableCell{
						text: core.format_unix_ns(ev.occurred_at)
					},
					ui.TableCell{
						text: ev.branch
					},
					ui.TableCell{
						text: ev.operation
					},
					ui.TableCell{
						text: core.short_commit(ev.commit_cid)
					},
				]
			}
		}
		scroll_x:        ui.scroll_horizontal_offset(ui.data_table_body_id('inspector-history-table'))
		scroll_y:        ui.scroll_offset(ui.data_table_body_id('inspector-history-table'))
		loading:         app.inspector.branches_loading
		striped:         true
		bordered:        true
		column_dividers: true
		empty_text:      '暂无变更历史'
		size:            .small
		theme:           inspector_ui_theme(p)
	}
}

fn inspector_s3_table_config(app &PollyApp, frame ui.Rect) ui.DataTableConfig {
	p := app.palette()
	files := app.inspector.s3_files
	sel_row := app.inspector.selected_s3_row
	return ui.DataTableConfig{
		id:              'inspector-s3-table'
		frame:           frame
		columns:         [
			ui.TableColumn{
				key:      'key'
				title:    '文件路径'
				flex:     1
				sortable: true
			},
			ui.TableColumn{
				key:      'size'
				title:    '大小'
				width:    86
				align:    .right
				sortable: true
			},
			ui.TableColumn{
				key:      'modified'
				title:    '修改时间'
				width:    146
				sortable: true
			},
		]
		row_count:       files.len
		row:             fn [files, sel_row] (index int) ui.TableRow {
			item := files[index]
			return ui.TableRow{
				key:      item.full_key
				selected: index == sel_row
				cells:    [
					ui.TableCell{
						text: item.display_key
					},
					ui.TableCell{
						text: item.size_label
					},
					ui.TableCell{
						text: item.last_modified
					},
				]
			}
		}
		scroll_x:        ui.scroll_horizontal_offset(ui.data_table_body_id('inspector-s3-table'))
		scroll_y:        ui.scroll_offset(ui.data_table_body_id('inspector-s3-table'))
		selection:       .single
		active_row:      sel_row
		sort_column:     app.inspector.s3_sort_col
		sort_direction:  app.inspector.s3_sort_dir
		hovered_row:     app.inspector.s3_hover_row
		loading:         app.inspector.s3_loading
		striped:         true
		bordered:        true
		column_dividers: true
		empty_text:      if app.inspector.s3_err != '' {
			app.inspector.s3_err
		} else {
			'当前分支暂无 S3 文件，点击「上传文件...」添加'
		}
		size:            .small
		theme:           inspector_ui_theme(p)
	}
}

fn build_scrollable_data_table(cfg ui.DataTableConfig) ?ui.Element {
	layout := ui.data_table_layout(cfg)
	el := ui.data_table(cfg) or { return none }
	body_id := ui.data_table_body_id(cfg.id)
	needs_h_scroll := layout.content_width > layout.body.width + 0.5
	mode := if needs_h_scroll { ui.ScrollMode.both } else { ui.ScrollMode.vertical_only }
	return patch_scroll_element(el, body_id, mode)
}

fn patch_scroll_element(el ui.Element, target_id string, mode ui.ScrollMode) ui.Element {
	if el.kind == .scroll && el.id == target_id {
		return ui.Element{
			...el
			persistent_scrollbars: true
			scroll_mode:           mode
		}
	}
	if el.children.len == 0 {
		return el
	}
	mut next_children := []ui.Element{cap: el.children.len}
	for ch in el.children {
		next_children << patch_scroll_element(ch, target_id, mode)
	}
	return ui.Element{
		...el
		children: next_children
	}
}

fn inspector_branch_options(app &PollyApp) ([]string, string) {
	mut opts := []string{}
	for b in app.inspector.branches {
		if b.name != '' && b.name !in opts {
			opts << b.name
		}
	}
	db := app.inspected_database()
	cur := if app.inspector.active_branch != '' {
		app.inspector.active_branch
	} else if db.default_branch != '' {
		db.default_branch
	} else {
		'main'
	}
	if opts.len == 0 {
		opts << cur
	} else if cur !in opts {
		opts.insert(0, cur)
	}
	return opts, cur
}

fn build_inspector_sheet(app &PollyApp, frame ui.Rect) []ui.Element {
	if !app.inspector.open {
		return []ui.Element{}
	}
	p := app.palette()
	// Pass content_height > 0 so sheet_spec sets has_body=true and computes the real body height.
	probe := inspector_sheet_config(app, frame, [], 1)
	layout := ui.sheet_layout(probe) or { return []ui.Element{} }
	body_w := layout.content_width
	body_h := if layout.body.height > 120 { layout.body.height } else { 360.0 }
	// Keep sheet body content inside the viewport so the outer sheet does not add a nested scrollbar;
	// scrolling lives inside each DataTable with visible scrollbars.
	inner_h := if body_h > 32 { body_h - 16.0 } else { body_h }

	tab_cfg := inspector_tab_bar_config(app, body_w)
	tab_el := ui.tab_bar(tab_cfg) or { return []ui.Element{} }
	tab_h := tab_cfg.frame.height

	mut body := [tab_el]
	y := tab_h + 12.0
	avail_h := if inner_h > y + 80 { inner_h - y } else { 260.0 }

	if app.inspector.tab_state.selected == 's3' {
		body << build_inspector_s3_tab(app, p, body_w, y, avail_h)
	} else {
		body << build_inspector_branches_tab(app, p, body_w, y, avail_h)
	}

	sheet_cfg := inspector_sheet_config(app, frame, body, inner_h)
	sheet_el := ui.sheet(sheet_cfg) or { return []ui.Element{} }
	return [sheet_el]
}

fn build_inspector_branches_tab(app &PollyApp, p ThemePalette, w f64, top_y f64, avail_h f64) []ui.Element {
	db := app.inspected_database()
	if db.is_system || db.engine != 'pollytree' {
		return [
			ui.label('insp-branch-unsupported', '仅 PollyTree 目录仓库数据库支持版本分支管理（当前库类型: ${db.engine}）。',
				ui.rect(0, top_y + 12, w, 40), ui.TextStyle{
				color: p.muted_text
				size:  13
				lines: 2
			}),
		]
	}

	mut out := []ui.Element{}
	mut y := top_y

	// Row 1: Switch active branch via native dropdown + refresh
	branch_opts, current_branch := inspector_branch_options(app)
	out << ui.label('insp-switch-lbl', '切换分支', ui.rect(0, y + 5, 62, 18), modal_label_style(p))
	drop_w := if w > 200 { w - 134 } else { 110.0 }
	out << ui.dropdown('insp-branch-select', current_branch, branch_opts, ui.rect(66, y,
		drop_w, 28), modal_field_box(p), modal_input_style(p))
	out << modal_secondary_button(p, 'btn-insp-refresh-branches', ui.rect(w - 60, y, 60,
		28), '刷新')
	y += 36

	// Row 2: Create new branch input + button
	input_w := if w > 180 { w - 90 } else { 110.0 }
	out << ui.text_field_with_change_and_submit('insp-new-branch', 'btn-insp-create-branch',
		'基于当前分支新建，如 feat/v2', app.inspector.new_branch_name, ui.rect(0, y, input_w,
		28), modal_field_box(p), modal_input_style(p), 0)
	out << modal_primary_button(p, 'btn-insp-create-branch', ui.rect(input_w + 8, y, 82,
		28), '+ 建分支')
	y += 36

	// Feedback line if error/notice
	if app.inspector.feedback != '' {
		out << ui.label('insp-branch-feedback', app.inspector.feedback, ui.rect(0, y, w,
			18), ui.TextStyle{
			color: if app.inspector.feedback_is_err { p.error_text } else { p.status_running }
			size:  11.5
		})
		y += 22
	}

	rem_h := if avail_h > (y - top_y) + 140 { avail_h - (y - top_y) } else { 220.0 }
	branches_h := rem_h * 0.50
	history_h := rem_h - branches_h - 28.0

	if table_el := build_scrollable_data_table(inspector_branches_table_config(app, ui.rect(0,
		y, w, branches_h)))
	{
		out << table_el
	}
	y += branches_h + 10.0

	out << ui.label('insp-history-title', '最近变更历史', ui.rect(0, y, w, 18), modal_label_style(p))
	y += 20.0

	if hist_el := build_scrollable_data_table(inspector_history_table_config(app, ui.rect(0,
		y, w, if history_h > 90 { history_h } else { 110.0 })))
	{
		out << hist_el
	}
	return out
}

fn build_inspector_s3_tab(app &PollyApp, p ThemePalette, w f64, top_y f64, avail_h f64) []ui.Element {
	inst := app.current_instance()
	rt := app.manager.cached_snapshot(inst.id, inst.pg_port)
	db := app.inspected_database()
	if db.is_system || db.engine != 'pollytree' {
		return [
			ui.label('insp-s3-unsupported', '仅 PollyTree 数据库支持 S3 文件对象存储（当前库类型: ${db.engine}）。',
				ui.rect(0, top_y + 12, w, 40), ui.TextStyle{
				color: p.muted_text
				size:  13
				lines: 2
			}),
		]
	}

	if !inst.s3_api_enabled {
		return [
			ui.label('insp-s3-off-title', '当前实例尚未开启 S3 兼容接口', ui.rect(0, top_y + 14,
				w, 24), ui.TextStyle{
				color: p.title_text
				size:  14
				bold:  true
			}),
			ui.label('insp-s3-off-desc', '开启 S3 接口并启动实例后，即可在此直接浏览、上传、下载和删除该数据库下的 S3 文件。',
				ui.rect(0, top_y + 42, w, 40), ui.TextStyle{
				color: p.muted_text
				size:  12.5
				lines: 2
			}),
			modal_primary_button(p, 'btn-insp-open-settings', ui.rect(0, top_y + 92, 156,
				30), '打开 Server Settings'),
		]
	}

	if rt.status != .running {
		return [
			ui.label('insp-s3-stopped-title', '实例尚未运行', ui.rect(0, top_y + 14, w, 24),
				ui.TextStyle{
				color: p.title_text
				size:  14
				bold:  true
			}),
			ui.label('insp-s3-stopped-desc', '请先启动 ${inst.name}，再通过本地 S3 接口 (${inst.s3_api_addr}) 浏览文件列表。',
				ui.rect(0, top_y + 42, w, 40), ui.TextStyle{
				color: p.muted_text
				size:  12.5
				lines: 2
			}),
			modal_primary_button(p, 'btn-insp-start-instance', ui.rect(0, top_y + 92, 120,
				30), '立即启动实例'),
		]
	}

	mut out := []ui.Element{}
	mut y := top_y
	branch_opts, current_branch := inspector_branch_options(app)

	// Row 1: Branch dropdown selector + prefix filter + refresh
	branch_drop_w := 136.0
	out << ui.dropdown('insp-s3-branch-select', current_branch, branch_opts, ui.rect(0,
		y, branch_drop_w, 28), modal_field_box(p), modal_input_style(p))
	filter_x := branch_drop_w + 8.0
	filter_w := if w > filter_x + 120 { w - filter_x - 68.0 } else { 90.0 }
	out << ui.text_field_with_change_and_submit('insp-s3-prefix', 'btn-insp-refresh-s3',
		'前缀筛选，如 docs/', app.inspector.s3_prefix, ui.rect(filter_x, y, filter_w,
		28), modal_field_box(p), modal_input_style(p), 0)
	out << modal_secondary_button(p, 'btn-insp-refresh-s3', ui.rect(w - 60, y, 60, 28),
		'刷新')
	y += 36

	// Row 2: Action buttons (Upload, Download, Copy Key, Delete)
	has_sel := app.inspector.selected_s3_row >= 0
		&& app.inspector.selected_s3_row < app.inspector.s3_files.len
	out << modal_primary_button(p, 'btn-insp-s3-upload', ui.rect(0, y, 96, 28), '上传文件...')
	out << toolbar_button(p, 'btn-insp-s3-download', '下载', ui.rect(104, y, 64, 28), has_sel,
		false, 6)
	out << toolbar_button(p, 'btn-insp-s3-copy', '复制路径', ui.rect(176, y, 80, 28), has_sel,
		false, 6)
	del_label := if app.inspector.confirm_delete_s3 { '确认删除' } else { '删除' }
	out << toolbar_button(p, 'btn-insp-s3-delete', del_label, ui.rect(264, y, if app.inspector.confirm_delete_s3 {
		78.0
	} else {
		60.0
	}, 28), has_sel, app.inspector.confirm_delete_s3, 6)
	y += 36

	if app.inspector.feedback != '' {
		out << ui.label('insp-s3-feedback', app.inspector.feedback, ui.rect(0, y, w, 18),
			ui.TextStyle{
			color: if app.inspector.feedback_is_err { p.error_text } else { p.status_running }
			size:  11.5
		})
		y += 22
	}

	table_h := if avail_h > (y - top_y) + 120 { avail_h - (y - top_y) } else { 200.0 }
	if table_el := build_scrollable_data_table(inspector_s3_table_config(app, ui.rect(0,
		y, w, table_h)))
	{
		out << table_el
	}
	return out
}
