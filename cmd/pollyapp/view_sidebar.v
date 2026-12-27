module main

import cmd.pollyapp.core
import ui

const sidebar_footer_height = 38.0

fn status_dot_color(p ThemePalette, status core.InstanceStatus) u32 {
	return match status {
		.running { p.status_running }
		.starting { p.status_starting }
		.conflict { p.status_error }
		.error { p.status_error }
		.stopped { p.status_stopped }
	}
}

fn status_label_text(rt core.InstanceRuntime) string {
	return match rt.status {
		.running {
			if rt.external {
				'Running (External pollyd)'
			} else {
				'Running'
			}
		}
		.starting {
			'Starting...'
		}
		.conflict {
			if rt.conflict_pid > 0 {
				'Port in use (${rt.conflict_process}, PID ${rt.conflict_pid})'
			} else {
				'Port in use (${rt.conflict_process})'
			}
		}
		.error {
			'Error'
		}
		.stopped {
			'Stopped'
		}
	}
}

fn build_sidebar(mut app PollyApp, frame ui.Rect, sb_width f64) ui.Element {
	p := app.palette()
	list_height := if frame.height > sidebar_footer_height + 16 {
		frame.height - sidebar_footer_height
	} else {
		60.0
	}
	mut items := []ui.Element{cap: app.config.instances.len}
	mut y := 12.0
	card_w := if sb_width > 40 { sb_width - 20.0 } else { 120.0 }
	card_h := 56.0

	for inst in app.config.instances {
		rt := app.manager.cached_snapshot(inst.id, inst.pg_port)
		selected := inst.id == app.config.selected_id
		card_bg := if selected { p.sidebar_card_sel } else { p.sidebar_bg }
		name_col := if selected { p.sidebar_text_sel } else { p.sidebar_text }
		sub_col := if selected { p.sidebar_sub_sel } else { p.sidebar_sub }
		mode_tag := if inst.trust_local { 'local' } else { 'auth' }
		ver_part := if app.bins.pollyd_version != '' { ' – v${app.bins.pollyd_version}' } else { '' }
		sub := 'Port ${inst.pg_port}${ver_part} · ${mode_tag}'
		dot_color := status_dot_color(p, rt.status)
		// On dark-mode blue selection card, give the status dot a crisp white ring so every status color pops.
		dot_ring := if selected && p.is_dark { 1.5 } else { 0.0 }

		mut card := ui.button_view('inst-select:${inst.id}', ui.rect(10, y, card_w, card_h),
			ui.BoxStyle{
			bg:     card_bg
			radius: 8
		}, [
			ui.view('inst-dot-${inst.id}', ui.rect(11, 21, 13, 13), ui.BoxStyle{
				bg:            dot_color
				radius:        6.5
				border_color:  0xffffff
				border_left:   dot_ring
				border_top:    dot_ring
				border_right:  dot_ring
				border_bottom: dot_ring
			}, []),
			ui.label('inst-name-${inst.id}', inst.name, ui.rect(32, 8, card_w - 40, 20),
				ui.TextStyle{
				color: name_col
				size:  13.5
				bold:  true
			}),
			ui.label('inst-sub-${inst.id}', sub, ui.rect(32, 29, card_w - 40, 18), ui.TextStyle{
				color: sub_col
				size:  11.5
			}),
		])
		card = ui.Element{
			...card
			key: inst.id
		}
		items << card
		y += card_h + 6.0
	}

	scroll_list := ui.scroll('sidebar-scroll', ui.rect(0, 0, sb_width - 1, list_height),
		p.sidebar_bg, items)

	can_remove := app.config.instances.len > 1
	remove_text := if app.confirm_delete { '确认删' } else { '−' }
	remove_w := if app.confirm_delete { 54.0 } else { 32.0 }
	remove_color := if app.confirm_delete {
		p.error_text
	} else if can_remove {
		p.sidebar_icon
	} else {
		p.sidebar_icon_dim
	}

	footer := ui.view('sidebar-footer', ui.rect(0, frame.height - sidebar_footer_height,
		sb_width - 1, sidebar_footer_height), ui.BoxStyle{
		bg:           p.sidebar_bg
		border_color: p.sidebar_border
		border_top:   1
	}, [
		ui.with_tooltip(ui.button('btn-add-instance', '+', ui.rect(8, 4, 32, 30), ui.BoxStyle{
			transparent: true
			radius:      6
		}, ui.TextStyle{
			color: p.sidebar_icon
			size:  20
			align: .center
		}), '新建服务器实例'),
		ui.Element{
			...ui.with_tooltip(ui.button('btn-remove-instance', remove_text, ui.rect(42, 4,
				remove_w, 30), ui.BoxStyle{
				transparent: true
				radius:      6
			}, ui.TextStyle{
				color: remove_color
				size:  if app.confirm_delete { 12.0 } else { 20.0 }
				bold:  app.confirm_delete
				align: .center
			}), '移除选中实例'),
			enabled: can_remove
		},
	])

	return ui.view('sidebar-root', ui.rect(0, 0, sb_width, frame.height), ui.BoxStyle{
		bg:           p.sidebar_bg
		border_color: p.sidebar_border
		border_right: 1
	}, [
		scroll_list,
		footer,
	])
}

fn build_sidebar_resizer(app &PollyApp, frame ui.Rect, sb_width f64) ui.Element {
	p := app.palette()
	mut children := []ui.Element{}
	if app.resizing_sidebar {
		children << ui.view('sidebar-resizer-line', ui.rect(3, 0, 2, frame.height), ui.BoxStyle{
			bg: p.btn_primary_bg
		}, [])
	}
	return ui.draggable_view_with_cursor('sidebar-resizer', ui.rect(sb_width - 4, 0, 8,
		frame.height), ui.BoxStyle{
		transparent: true
	}, ui.cursor_resize_ew, children)
}
