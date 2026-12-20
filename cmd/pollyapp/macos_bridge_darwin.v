module main

#flag darwin -framework AppKit
#include "@VMODROOT/cmd/pollyapp/macos_bridge_darwin.h"

fn C.pollyapp_install_tray_window_hooks(on_terminate fn ())
fn C.pollyapp_show_main_window()
fn C.pollyapp_hide_main_window()
fn C.pollyapp_prepare_quit()
fn C.pollyapp_mark_status_bar_template()
fn C.pollyapp_is_system_dark() bool
fn C.pollyapp_apply_window_theme(mode int)

fn on_macos_will_terminate() {
	mut app := get_app()
	if !app.closing {
		app.closing = true
		app.manager.stop_all()
	}
}

fn platform_install_tray_window_hooks(_handle voidptr, _icon_path string) {
	C.pollyapp_install_tray_window_hooks(on_macos_will_terminate)
}

fn platform_show_main_window() {
	C.pollyapp_show_main_window()
}

fn platform_hide_main_window() {
	C.pollyapp_hide_main_window()
}

fn platform_prepare_quit() {
	C.pollyapp_prepare_quit()
}

fn platform_mark_tray_icon_template() {
	C.pollyapp_mark_status_bar_template()
}

fn platform_is_system_dark() bool {
	return C.pollyapp_is_system_dark()
}

fn platform_apply_window_theme(theme string) {
	mode := match theme {
		'light' { 1 }
		'dark' { 2 }
		else { 0 }
	}
	C.pollyapp_apply_window_theme(mode)
}
