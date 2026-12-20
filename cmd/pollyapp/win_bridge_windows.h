#ifndef POLLYAPP_WIN_BRIDGE_H
#define POLLYAPP_WIN_BRIDGE_H

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <stdbool.h>
#include <stdint.h>

typedef void (*pollyapp_win_terminate_cb_t)(void);
typedef HRESULT (WINAPI *pollyapp_dwm_set_attr_fn)(HWND, DWORD, LPCVOID, DWORD);

static HWND pollyapp_win_hwnd = NULL;
static WNDPROC pollyapp_win_orig_proc = NULL;
static bool pollyapp_win_allow_quit = false;
static pollyapp_win_terminate_cb_t pollyapp_win_terminate_cb = NULL;
static HICON pollyapp_win_icon_big = NULL;
static HICON pollyapp_win_icon_small = NULL;

static bool pollyapp_win_is_system_dark(void) {
    HKEY hkey = NULL;
    const wchar_t *subkey = L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
    if (RegOpenKeyExW(HKEY_CURRENT_USER, subkey, 0, KEY_READ, &hkey) != ERROR_SUCCESS) {
        return false;
    }
    DWORD val = 1;
    DWORD val_size = sizeof(val);
    DWORD type = 0;
    LONG rc = RegQueryValueExW(hkey, L"AppsUseLightTheme", NULL, &type, (LPBYTE)&val, &val_size);
    RegCloseKey(hkey);
    if (rc != ERROR_SUCCESS || type != REG_DWORD) {
        return false;
    }
    return val == 0;
}

static void pollyapp_win_apply_theme(int mode) {
    if (!pollyapp_win_hwnd || !IsWindow(pollyapp_win_hwnd)) {
        return;
    }
    BOOL use_dark = (mode == 2) || (mode == 0 && pollyapp_win_is_system_dark());
    HMODULE dwm = LoadLibraryW(L"dwmapi.dll");
    if (!dwm) return;
    pollyapp_dwm_set_attr_fn set_attr = (pollyapp_dwm_set_attr_fn)GetProcAddress(dwm, "DwmSetWindowAttribute");
    if (set_attr) {
        // 20 = DWMWA_USE_IMMERSIVE_DARK_MODE (Win10 20H1+ / Win11), 19 = legacy Win10 1903
        if (FAILED(set_attr(pollyapp_win_hwnd, 20, &use_dark, sizeof(use_dark)))) {
            set_attr(pollyapp_win_hwnd, 19, &use_dark, sizeof(use_dark));
        }
    }
    FreeLibrary(dwm);
    SetWindowPos(pollyapp_win_hwnd, NULL, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
}

static void pollyapp_win_set_window_icon(HWND hwnd, const wchar_t *ico_path) {
    if (!hwnd || !ico_path || ico_path[0] == L'\0') return;
    HICON big = (HICON)LoadImageW(NULL, ico_path, IMAGE_ICON,
        GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON), LR_LOADFROMFILE);
    HICON small_icon = (HICON)LoadImageW(NULL, ico_path, IMAGE_ICON,
        GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_LOADFROMFILE);
    if (big) {
        SendMessageW(hwnd, WM_SETICON, ICON_BIG, (LPARAM)big);
        if (pollyapp_win_icon_big) DestroyIcon(pollyapp_win_icon_big);
        pollyapp_win_icon_big = big;
    }
    if (small_icon) {
        SendMessageW(hwnd, WM_SETICON, ICON_SMALL, (LPARAM)small_icon);
        if (pollyapp_win_icon_small) DestroyIcon(pollyapp_win_icon_small);
        pollyapp_win_icon_small = small_icon;
    }
}

static LRESULT CALLBACK pollyapp_win_subclass_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_CLOSE && !pollyapp_win_allow_quit) {
        ShowWindow(hwnd, SW_HIDE);
        return 0;
    }
    if ((msg == WM_ENDSESSION && wp != 0) || msg == WM_DESTROY) {
        if (pollyapp_win_terminate_cb) {
            pollyapp_win_terminate_cb();
        }
    }
    if (pollyapp_win_orig_proc) {
        return CallWindowProcW(pollyapp_win_orig_proc, hwnd, msg, wp, lp);
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static void pollyapp_win_install_hooks(void *hwnd_ptr, const wchar_t *ico_path,
                                       pollyapp_win_terminate_cb_t on_terminate) {
    pollyapp_win_terminate_cb = on_terminate;
    HWND hwnd = (HWND)hwnd_ptr;
    if (!hwnd || !IsWindow(hwnd)) return;
    pollyapp_win_hwnd = hwnd;
    if (!pollyapp_win_orig_proc) {
        pollyapp_win_orig_proc = (WNDPROC)SetWindowLongPtrW(
            hwnd, GWLP_WNDPROC, (LONG_PTR)pollyapp_win_subclass_proc);
    }
    pollyapp_win_set_window_icon(hwnd, ico_path);
}

static void pollyapp_win_show_window(void) {
    if (!pollyapp_win_hwnd || !IsWindow(pollyapp_win_hwnd)) return;
    if (IsIconic(pollyapp_win_hwnd)) {
        ShowWindow(pollyapp_win_hwnd, SW_RESTORE);
    } else {
        ShowWindow(pollyapp_win_hwnd, SW_SHOW);
    }
    SetForegroundWindow(pollyapp_win_hwnd);
}

static void pollyapp_win_hide_window(void) {
    if (!pollyapp_win_hwnd || !IsWindow(pollyapp_win_hwnd)) return;
    ShowWindow(pollyapp_win_hwnd, SW_HIDE);
}

static void pollyapp_win_prepare_quit(void) {
    pollyapp_win_allow_quit = true;
}

#endif
#endif
