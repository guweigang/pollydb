module main

struct ThemePalette {
	is_dark              bool
	// Sidebar
	sidebar_bg           u32
	sidebar_border       u32
	sidebar_card_sel     u32
	sidebar_text         u32
	sidebar_text_sel     u32
	sidebar_sub          u32
	sidebar_sub_sel      u32
	sidebar_icon         u32
	sidebar_icon_dim     u32
	// Main area
	main_bg              u32
	header_bg            u32
	header_border        u32
	title_text           u32
	body_text            u32
	muted_text           u32
	// Toolbar buttons (matches Postgres.app light & dark)
	btn_bg               u32
	btn_border           u32
	btn_text             u32
	btn_disabled_bg      u32
	btn_disabled_border  u32
	btn_disabled_text    u32
	btn_primary_bg       u32
	btn_primary_text     u32
	// Endpoint pills
	pill_gh_bg           u32
	pill_gh_border       u32
	pill_gh_text         u32
	pill_s3_bg           u32
	pill_s3_border       u32
	pill_s3_text         u32
	pill_blob_bg         u32
	pill_blob_border     u32
	pill_blob_text       u32
	pill_off_bg          u32
	pill_off_border      u32
	pill_off_text        u32
	// Database grid cards
	db_card_bg           u32
	db_card_sel_bg       u32
	db_card_text         u32
	db_card_sub          u32
	db_card_sel_sub      u32
	// Status bar
	status_bar_bg        u32
	status_bar_border    u32
	link_text            u32
	// Modals & Inputs
	modal_bg             u32
	modal_footer_bg      u32
	modal_border         u32
	modal_close_bg       u32
	input_bg             u32
	input_border         u32
	input_text           u32
	log_bg               u32
	log_text             u32
	chip_active_bg       u32
	chip_active_border   u32
	chip_active_text     u32
	// Semantic accents
	error_text           u32
	status_running       u32
	status_starting      u32
	status_error         u32
	status_stopped       u32
}

fn light_palette() ThemePalette {
	return ThemePalette{
		is_dark:             false
		sidebar_bg:          0xebe9ec
		sidebar_border:      0xd5d3d7
		sidebar_card_sel:    0xd4d2d6
		sidebar_text:        0x1f2328
		sidebar_text_sel:    0x111827
		sidebar_sub:         0x57606a
		sidebar_sub_sel:     0x374151
		sidebar_icon:        0x374151
		sidebar_icon_dim:    0xb0b5bc
		main_bg:             0xffffff
		header_bg:           0xffffff
		header_border:       0xe5e7eb
		title_text:          0x111827
		body_text:           0x1f2937
		muted_text:          0x6b7280
		btn_bg:              0xffffff
		btn_border:          0xd1d5db
		btn_text:            0x111827
		btn_disabled_bg:     0xf3f4f6
		btn_disabled_border: 0xe5e7eb
		btn_disabled_text:   0x9ca3af
		btn_primary_bg:      0x2563eb
		btn_primary_text:    0xffffff
		pill_gh_bg:          0xeff6ff
		pill_gh_border:      0xbfdbfe
		pill_gh_text:        0x1d4ed8
		pill_s3_bg:          0xecfdf5
		pill_s3_border:      0xa7f3d0
		pill_s3_text:        0x047857
		pill_blob_bg:        0xf5f3ff
		pill_blob_border:    0xddd6fe
		pill_blob_text:      0x6d28d9
		pill_off_bg:         0xf3f4f6
		pill_off_border:     0xe5e7eb
		pill_off_text:       0x6b7280
		db_card_bg:          0xffffff
		db_card_sel_bg:      0xa8d1ff
		db_card_text:        0x111827
		db_card_sub:         0x9ca3af
		db_card_sel_sub:     0x1e3a8a
		status_bar_bg:       0xf8f9fa
		status_bar_border:   0xe5e7eb
		link_text:           0x2563eb
		modal_bg:            0xffffff
		modal_footer_bg:     0xf9fafb
		modal_border:        0xd1d5db
		modal_close_bg:      0xf3f4f6
		input_bg:            0xffffff
		input_border:        0xd1d5db
		input_text:          0x111827
		log_bg:              0xf8fafc
		log_text:            0x1e293b
		chip_active_bg:      0xdbeafe
		chip_active_border:  0x3b82f6
		chip_active_text:    0x1d4ed8
		error_text:          0xdc2626
		status_running:      0x28a745
		status_starting:     0xeab308
		status_error:        0xdc2626
		status_stopped:      0x9ca3af
	}
}

fn dark_palette() ThemePalette {
	return ThemePalette{
		is_dark:             true
		sidebar_bg:          0x2a2a2e
		sidebar_border:      0x3a3a3f
		sidebar_card_sel:    0x3b76d8
		sidebar_text:        0xe5e7eb
		sidebar_text_sel:    0xffffff
		sidebar_sub:         0x9ca3af
		sidebar_sub_sel:     0xdbeafe
		sidebar_icon:        0xd1d5db
		sidebar_icon_dim:    0x52525b
		main_bg:             0x1e1e20
		header_bg:           0x1e1e20
		header_border:       0x323236
		title_text:          0xf9fafb
		body_text:           0xe5e7eb
		muted_text:          0x9ca3af
		btn_bg:              0x46464a
		btn_border:          0x58585e
		btn_text:            0xf3f4f6
		btn_disabled_bg:     0x323236
		btn_disabled_border: 0x3e3e44
		btn_disabled_text:   0x6b7280
		btn_primary_bg:      0x2b6de9
		btn_primary_text:    0xffffff
		pill_gh_bg:          0x1e2b45
		pill_gh_border:      0x2e4a7d
		pill_gh_text:        0x93c5fd
		pill_s3_bg:          0x163329
		pill_s3_border:      0x245946
		pill_s3_text:        0x6ee7b7
		pill_blob_bg:        0x2a2244
		pill_blob_border:    0x453573
		pill_blob_text:      0xc4b5fd
		pill_off_bg:         0x2c2c30
		pill_off_border:     0x3f3f46
		pill_off_text:       0x9ca3af
		db_card_bg:          0x1e1e20
		db_card_sel_bg:      0x3a3a3f
		db_card_text:        0xf3f4f6
		db_card_sub:         0x9ca3af
		db_card_sel_sub:     0xd1d5db
		status_bar_bg:       0x252528
		status_bar_border:   0x323236
		link_text:           0x60a5fa
		modal_bg:            0x26262a
		modal_footer_bg:     0x202024
		modal_border:        0x3f3f46
		modal_close_bg:      0x3a3a3f
		input_bg:            0x1b1b1e
		input_border:        0x44444b
		input_text:          0xf3f4f6
		log_bg:              0x18181b
		log_text:            0xe2e8f0
		chip_active_bg:      0x1e3a5f
		chip_active_border:  0x3b82f6
		chip_active_text:    0x93c5fd
		error_text:          0xf87171
		status_running:      0x34d399
		status_starting:     0xfbbf24
		status_error:        0xf87171
		status_stopped:      0x71717a
	}
}

fn (app &PollyApp) is_dark_mode() bool {
	return match app.config.theme {
		'dark' { true }
		'light' { false }
		else { app.system_dark }
	}
}

fn (app &PollyApp) palette() ThemePalette {
	return if app.is_dark_mode() { dark_palette() } else { light_palette() }
}

fn theme_mode_label(mode string) string {
	return match mode {
		'dark' { '深色' }
		'light' { '浅色' }
		else { '跟随系统' }
	}
}
