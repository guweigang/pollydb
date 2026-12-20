module main

#flag windows -luser32 -ladvapi32
#include "@VMODROOT/cmd/pollyapp/win_bridge_windows.h"

fn C.pollyapp_win_install_hooks(hwnd voidptr, ico_path &u16, on_terminate fn ())
fn C.pollyapp_win_show_window()
fn C.pollyapp_win_hide_window()
fn C.pollyapp_win_prepare_quit()
fn C.pollyapp_win_is_system_dark() bool
fn C.pollyapp_win_apply_theme(mode int)

fn on_windows_will_terminate() {
	mut app := get_app()
	if !app.closing {
		app.closing = true
		app.manager.stop_all()
	}
}

fn platform_install_tray_window_hooks(handle voidptr, icon_path string) {
	wide_icon := icon_path.to_wide()
	C.pollyapp_win_install_hooks(handle, wide_icon, on_windows_will_terminate)
	unsafe { free(wide_icon) }
}

fn platform_show_main_window() {
	C.pollyapp_win_show_window()
}

fn platform_hide_main_window() {
	C.pollyapp_win_hide_window()
}

fn platform_prepare_quit() {
	C.pollyapp_win_prepare_quit()
}

fn platform_mark_tray_icon_template() {}

fn platform_is_system_dark() bool {
	return C.pollyapp_win_is_system_dark()
}

fn platform_apply_window_theme(theme string) {
	mode := match theme {
		'light' { 1 }
		'dark' { 2 }
		else { 0 }
	}
	C.pollyapp_win_apply_theme(mode)
}
