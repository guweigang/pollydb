module main

$if !macos && !windows {
	fn platform_install_tray_window_hooks(_handle voidptr, _icon_path string) {}

	fn platform_show_main_window() {}

	fn platform_hide_main_window() {}

	fn platform_prepare_quit() {}

	fn platform_mark_tray_icon_template() {}

	fn platform_is_system_dark() bool {
		return false
	}

	fn platform_apply_window_theme(_theme string) {}
}
