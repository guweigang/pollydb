module main

import cmd.pollyapp.core
import os

const embedded_polly_logo = $embed_file('../../assets/pollydb_logo.png')
const embedded_db_icon = $embed_file('assets/database_icon.png')
const embedded_tray_icon = $embed_file('assets/PollyTrayTemplate.png')
const embedded_win_ico = $embed_file('assets/PollyDB.ico')
const embedded_logo_light_bmp = $embed_file('assets/logo_light.bmp')
const embedded_logo_dark_bmp = $embed_file('assets/logo_dark.bmp')
const embedded_db_light_bmp = $embed_file('assets/db_light.bmp')
const embedded_db_light_sel_bmp = $embed_file('assets/db_light_sel.bmp')
const embedded_db_dark_bmp = $embed_file('assets/db_dark.bmp')
const embedded_db_dark_sel_bmp = $embed_file('assets/db_dark_sel.bmp')

struct AppAssets {
	logo_path           string
	logo_dark_path      string
	db_icon_path        string
	db_icon_sel_path    string
	db_icon_dark_path   string
	db_icon_dark_sel    string
	tray_icon_spec      string
	win_icon_path       string
}

fn (a AppAssets) logo_for(is_dark bool) string {
	$if windows {
		return if is_dark { a.logo_dark_path } else { a.logo_path }
	} $else {
		return a.logo_path
	}
}

fn (a AppAssets) db_icon_for(is_dark bool, selected bool) string {
	$if windows {
		if is_dark {
			return if selected { a.db_icon_dark_sel } else { a.db_icon_dark_path }
		}
		return if selected { a.db_icon_sel_path } else { a.db_icon_path }
	} $else {
		return a.db_icon_path
	}
}

fn prepare_assets() AppAssets {
	cache_dir := os.join_path(core.app_support_dir(), 'assets_cache')
	os.mkdir_all(cache_dir) or {}

	$if windows {
		ico_path := os.join_path(cache_dir, 'PollyDB.ico')
		logo_l := os.join_path(cache_dir, 'logo_light.bmp')
		logo_d := os.join_path(cache_dir, 'logo_dark.bmp')
		db_l := os.join_path(cache_dir, 'db_light.bmp')
		db_ls := os.join_path(cache_dir, 'db_light_sel.bmp')
		db_d := os.join_path(cache_dir, 'db_dark.bmp')
		db_ds := os.join_path(cache_dir, 'db_dark_sel.bmp')

		write_if_needed(ico_path, embedded_win_ico.to_bytes())
		write_if_needed(logo_l, embedded_logo_light_bmp.to_bytes())
		write_if_needed(logo_d, embedded_logo_dark_bmp.to_bytes())
		write_if_needed(db_l, embedded_db_light_bmp.to_bytes())
		write_if_needed(db_ls, embedded_db_light_sel_bmp.to_bytes())
		write_if_needed(db_d, embedded_db_dark_bmp.to_bytes())
		write_if_needed(db_ds, embedded_db_dark_sel_bmp.to_bytes())

		return AppAssets{
			logo_path:         logo_l
			logo_dark_path:    logo_d
			db_icon_path:      db_l
			db_icon_sel_path:  db_ls
			db_icon_dark_path: db_d
			db_icon_dark_sel:  db_ds
			tray_icon_spec:    ico_path
			win_icon_path:     ico_path
		}
	} $else {
		logo_path := os.join_path(cache_dir, 'pollydb_logo.png')
		db_icon_path := os.join_path(cache_dir, 'database_icon.png')
		tray_cache_path := os.join_path(cache_dir, 'PollyTrayTemplate.png')

		write_if_needed(logo_path, embedded_polly_logo.to_bytes())
		write_if_needed(db_icon_path, embedded_db_icon.to_bytes())
		write_if_needed(tray_cache_path, embedded_tray_icon.to_bytes())

		// Inside PollyDB.app, Contents/Resources/PollyTrayTemplate.png lets AppKit load via
		// imageNamed: with automatic isTemplate=YES; outside .app fall back to cached file.
		exe_dir := core.bundled_bin_dir()
		bundle_res_icon := os.join_path(os.dir(exe_dir), 'Resources', 'PollyTrayTemplate.png')
		tray_spec := if os.is_file(bundle_res_icon) {
			'PollyTrayTemplate'
		} else {
			tray_cache_path
		}
		return AppAssets{
			logo_path:      logo_path
			db_icon_path:   db_icon_path
			tray_icon_spec: tray_spec
		}
	}
}

fn write_if_needed(path string, data []u8) {
	if os.is_file(path) && os.file_size(path) == u64(data.len) {
		return
	}
	os.write_file_array(path, data) or {}
}
