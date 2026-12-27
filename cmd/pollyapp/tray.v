module main

import ui

fn (mut app PollyApp) build_tray_config() ui.TrayConfig {
	theme_items := [
		ui.menu_check_item('theme-system', '跟随系统', app.config.theme == 'system'),
		ui.menu_check_item('theme-light', '浅色模式', app.config.theme == 'light'),
		ui.menu_check_item('theme-dark', '深色模式', app.config.theme == 'dark'),
	]
	mut items := [
		ui.menu_item('tray-open', 'Open PollyDB'),
		ui.menu_item('tray-preferences', 'Preferences...'),
		ui.menu_item('tray-check-updates', 'Check for Updates...'),
		ui.menu_item('tray-about', 'About PollyDB'),
		ui.submenu('Appearance', theme_items),
		ui.menu_item('tray-quit', 'Quit'),
		ui.menu_separator(),
	]

	for inst in app.config.instances {
		rt := app.manager.cached_snapshot(inst.id, inst.pg_port)
		if rt.status == .running {
			suffix := if rt.external { 'Stop (External)' } else { 'Stop' }
			items << ui.menu_item('tray-toggle:${inst.id}', '🟢 ${inst.name} (:${inst.pg_port})  —  ${suffix}')
		} else if rt.status == .starting {
			items << ui.MenuItem{
				...ui.menu_item('tray-toggle:${inst.id}', '🟡 ${inst.name} (:${inst.pg_port}) · Starting...')
				enabled: false
			}
		} else if rt.status == .conflict {
			items << ui.MenuItem{
				...ui.menu_item('tray-preferences', '🔴 ${inst.name} (:${inst.pg_port}) · Port in use (${rt.conflict_process})')
			}
		} else if rt.status == .error {
			items << ui.menu_item('tray-toggle:${inst.id}', '🔴 ${inst.name} (:${inst.pg_port}) · Error  —  Start')
		} else {
			items << ui.menu_item('tray-toggle:${inst.id}', '⚪ ${inst.name} (:${inst.pg_port})  —  Start')
		}
	}

	return ui.TrayConfig{
		id:      'tray-open'
		title:   ''
		icon:    app.assets.tray_icon_spec
		tooltip: 'PollyDB'
		menu:    items
	}
}

fn (mut app PollyApp) sync_tray_menu(force bool) {
	if !ui.tray_supported() {
		return
	}
	sig := app.tray_state_signature()
	if !force && sig == app.last_tray_sig {
		return
	}
	app.last_tray_sig = sig
	ui.set_tray(app.build_tray_config())
	platform_mark_tray_icon_template()
}

fn (mut app PollyApp) tray_state_signature() string {
	mut parts := []string{cap: app.config.instances.len + 1}
	parts << 'theme:${app.config.theme}'
	for inst in app.config.instances {
		rt := app.manager.cached_snapshot(inst.id, inst.pg_port)
		parts << '${inst.id}:${inst.name}:${inst.pg_port}:${int(rt.status)}:${rt.external}'
	}
	return parts.join('|')
}
