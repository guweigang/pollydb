#ifndef POLLYAPP_MACOS_BRIDGE_H
#define POLLYAPP_MACOS_BRIDGE_H

#ifdef __APPLE__
#include <CoreGraphics/CoreGraphics.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>

static bool pollyapp_allow_quit = false;
static id pollyapp_main_window = NULL;
static id pollyapp_menu_observer = NULL;
typedef void (*pollyapp_terminate_cb_t)(void);
static pollyapp_terminate_cb_t pollyapp_terminate_cb = NULL;

static id pollyapp_nsapp(void) {
    Class cls = objc_getClass("NSApplication");
    return ((id (*)(Class, SEL))objc_msgSend)(cls, sel_registerName("sharedApplication"));
}

static id pollyapp_find_main_window(void) {
    if (pollyapp_main_window) {
        return pollyapp_main_window;
    }
    id app = pollyapp_nsapp();
    if (!app) return NULL;
    id windows = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
    if (!windows) return NULL;
    Class ui2_win_cls = objc_getClass("UI2Window");
    unsigned long count = ((unsigned long (*)(id, SEL))objc_msgSend)(windows, sel_registerName("count"));
    for (unsigned long i = 0; i < count; i++) {
        id win = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel_registerName("objectAtIndex:"), i);
        if (!win) continue;
        if (ui2_win_cls && ((bool (*)(id, SEL, Class))objc_msgSend)(win, sel_registerName("isKindOfClass:"), ui2_win_cls)) {
            pollyapp_main_window = win;
            return win;
        }
    }
    for (unsigned long i = 0; i < count; i++) {
        id win = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel_registerName("objectAtIndex:"), i);
        if (!win) continue;
        bool can_key = ((bool (*)(id, SEL))objc_msgSend)(win, sel_registerName("canBecomeKeyWindow"));
        if (can_key) {
            pollyapp_main_window = win;
            return win;
        }
    }
    return NULL;
}

static void pollyapp_show_main_window(void) {
    id app = pollyapp_nsapp();
    if (!app) return;
    ((void (*)(id, SEL, bool))objc_msgSend)(app, sel_registerName("activateIgnoringOtherApps:"), true);
    id win = pollyapp_find_main_window();
    if (!win) return;
    bool is_mini = ((bool (*)(id, SEL))objc_msgSend)(win, sel_registerName("isMiniaturized"));
    if (is_mini) {
        ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("deminiaturize:"), NULL);
    }
    ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("makeKeyAndOrderFront:"), NULL);
}

static void pollyapp_hide_main_window(void) {
    id win = pollyapp_find_main_window();
    if (!win) return;
    ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("orderOut:"), NULL);
}

static bool pollyapp_window_should_close(id self, SEL _cmd, id sender) {
    (void)self;
    (void)_cmd;
    if (pollyapp_allow_quit) {
        return true;
    }
    if (sender) {
        pollyapp_main_window = sender;
        ((void (*)(id, SEL, id))objc_msgSend)(sender, sel_registerName("orderOut:"), NULL);
    }
    return false;
}

static bool pollyapp_should_terminate_after_last_window_closed(id self, SEL _cmd, id sender) {
    (void)self;
    (void)_cmd;
    (void)sender;
    return false;
}

static bool pollyapp_should_reopen(id self, SEL _cmd, id sender, bool has_visible) {
    (void)self;
    (void)_cmd;
    (void)sender;
    if (!has_visible) {
        pollyapp_show_main_window();
    }
    return true;
}

static void pollyapp_will_terminate(id self, SEL _cmd, id notification) {
    (void)self;
    (void)_cmd;
    (void)notification;
    if (pollyapp_terminate_cb) {
        pollyapp_terminate_cb();
    }
}

static id pollyapp_make_status_dot_image(double r, double g, double b, bool draw_check) {
    const int px = 28; // @2x for crisp 14pt icon
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, px, px, 8, px * 4, cs,
                                             kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;
    CGContextSetRGBFillColor(ctx, r, g, b, 1.0);
    CGContextFillEllipseInRect(ctx, CGRectMake(3.0, 3.0, px - 6.0, px - 6.0));
    if (draw_check) {
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.96);
        CGContextSetLineWidth(ctx, 2.4);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextMoveToPoint(ctx, 9.0, 14.0);
        CGContextAddLineToPoint(ctx, 12.6, 10.2);
        CGContextAddLineToPoint(ctx, 19.2, 17.6);
        CGContextStrokePath(ctx);
    }
    CGImageRef cg = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!cg) return NULL;
    Class img_cls = objc_getClass("NSImage");
    id alloc_img = ((id (*)(Class, SEL))objc_msgSend)(img_cls, sel_registerName("alloc"));
    CGSize sz = {14.0, 14.0};
    id ns_img = ((id (*)(id, SEL, CGImageRef, CGSize))objc_msgSend)(
        alloc_img, sel_registerName("initWithCGImage:size:"), cg, sz);
    CGImageRelease(cg);
    if (ns_img) {
        ((void (*)(id, SEL, bool))objc_msgSend)(ns_img, sel_registerName("setTemplate:"), false);
        ns_img = ((id (*)(id, SEL))objc_msgSend)(ns_img, sel_registerName("autorelease"));
    }
    return ns_img;
}

static void pollyapp_decorate_menu_notification(id self, SEL _cmd, id notification) {
    (void)self;
    (void)_cmd;
    if (!notification) return;
    id menu = ((id (*)(id, SEL))objc_msgSend)(notification, sel_registerName("object"));
    if (!menu) return;
    id items = ((id (*)(id, SEL))objc_msgSend)(menu, sel_registerName("itemArray"));
    if (!items) return;
    unsigned long count = ((unsigned long (*)(id, SEL))objc_msgSend)(items, sel_registerName("count"));
    Class str_cls = objc_getClass("NSString");
    for (unsigned long i = 0; i < count; i++) {
        id item = ((id (*)(id, SEL, unsigned long))objc_msgSend)(items, sel_registerName("objectAtIndex:"), i);
        if (!item) continue;
        id title = ((id (*)(id, SEL))objc_msgSend)(item, sel_registerName("title"));
        if (!title) continue;
        const char *utf8 = ((const char *(*)(id, SEL))objc_msgSend)(title, sel_registerName("UTF8String"));
        if (!utf8) continue;

        id dot_img = NULL;
        const char *rest = NULL;
        // UTF-8 prefixes: 🟢 (F0 9F 9F A2), 🟡 (F0 9F 9F A1), 🔴 (F0 9F 94 B4), ⚪ (E2 9A AA)
        if (strncmp(utf8, "\xF0\x9F\x9F\xA2 ", 5) == 0) {
            dot_img = pollyapp_make_status_dot_image(0.18, 0.78, 0.35, true);
            rest = utf8 + 5;
        } else if (strncmp(utf8, "\xF0\x9F\x9F\xA1 ", 5) == 0) {
            dot_img = pollyapp_make_status_dot_image(0.92, 0.70, 0.08, false);
            rest = utf8 + 5;
        } else if (strncmp(utf8, "\xF0\x9F\x94\xB4 ", 5) == 0) {
            dot_img = pollyapp_make_status_dot_image(0.92, 0.28, 0.28, false);
            rest = utf8 + 5;
        } else if (strncmp(utf8, "\xE2\x9A\xAA ", 4) == 0) {
            dot_img = pollyapp_make_status_dot_image(0.56, 0.59, 0.64, false);
            rest = utf8 + 4;
        }
        if (dot_img && rest) {
            id clean_title = ((id (*)(Class, SEL, const char *))objc_msgSend)(
                str_cls, sel_registerName("stringWithUTF8String:"), rest);
            ((void (*)(id, SEL, id))objc_msgSend)(item, sel_registerName("setTitle:"), clean_title);
            ((void (*)(id, SEL, id))objc_msgSend)(item, sel_registerName("setImage:"), dot_img);
        }
    }
}

static void pollyapp_install_menu_status_decorator(void) {
    if (pollyapp_menu_observer) return;
    Class obs_cls = objc_getClass("PollyAppMenuObserver");
    if (!obs_cls) {
        obs_cls = objc_allocateClassPair(objc_getClass("NSObject"), "PollyAppMenuObserver", 0);
        class_addMethod(obs_cls, sel_registerName("menuDidBeginTracking:"), (IMP)pollyapp_decorate_menu_notification, "v@:@");
        objc_registerClassPair(obs_cls);
    }
    id alloc_obs = ((id (*)(Class, SEL))objc_msgSend)(obs_cls, sel_registerName("alloc"));
    pollyapp_menu_observer = ((id (*)(id, SEL))objc_msgSend)(alloc_obs, sel_registerName("init"));

    Class nc_cls = objc_getClass("NSNotificationCenter");
    id nc = ((id (*)(Class, SEL))objc_msgSend)(nc_cls, sel_registerName("defaultCenter"));
    Class str_cls = objc_getClass("NSString");
    id notif_name = ((id (*)(Class, SEL, const char *))objc_msgSend)(
        str_cls, sel_registerName("stringWithUTF8String:"), "NSMenuDidBeginTrackingNotification");
    ((void (*)(id, SEL, id, SEL, id, id))objc_msgSend)(
        nc, sel_registerName("addObserver:selector:name:object:"),
        pollyapp_menu_observer, sel_registerName("menuDidBeginTracking:"), notif_name, NULL);
}

static void pollyapp_install_tray_window_hooks(pollyapp_terminate_cb_t on_terminate) {
    pollyapp_terminate_cb = on_terminate;
    pollyapp_install_menu_status_decorator();
    Class del_cls = objc_getClass("UI2AppDelegate");
    if (!del_cls) return;

    // 1. Never terminate the app when the window is closed; keep running in the menu bar tray.
    class_replaceMethod(
        del_cls,
        sel_registerName("applicationShouldTerminateAfterLastWindowClosed:"),
        (IMP)pollyapp_should_terminate_after_last_window_closed,
        "B@:@"
    );
    // 2. Intercept the red close button (and Cmd+W) to hide the window instead of closing it.
    class_replaceMethod(
        del_cls,
        sel_registerName("windowShouldClose:"),
        (IMP)pollyapp_window_should_close,
        "B@:@"
    );
    // 3. Re-open the hidden window when clicking the Dock icon.
    class_replaceMethod(
        del_cls,
        sel_registerName("applicationShouldHandleReopen:hasVisibleWindows:"),
        (IMP)pollyapp_should_reopen,
        "B@:@B"
    );
    // 4. Always clean up managed pollyd children on Cmd+Q or system quit!
    class_replaceMethod(
        del_cls,
        sel_registerName("applicationWillTerminate:"),
        (IMP)pollyapp_will_terminate,
        "v@:@"
    );

    // 4. Refresh NSWindow's cached delegate selector flags so windowShouldClose: is invoked!
    id win = pollyapp_find_main_window();
    if (win) {
        ((void (*)(id, SEL, bool))objc_msgSend)(win, sel_registerName("setReleasedWhenClosed:"), false);
        id current_del = ((id (*)(id, SEL))objc_msgSend)(win, sel_registerName("delegate"));
        if (current_del) {
            ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("setDelegate:"), NULL);
            ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("setDelegate:"), current_del);
        }
    }
}

static void pollyapp_prepare_quit(void) {
    pollyapp_allow_quit = true;
}

static bool pollyapp_is_system_dark(void) {
    Class ud_cls = objc_getClass("NSUserDefaults");
    if (!ud_cls) return false;
    id defaults = ((id (*)(Class, SEL))objc_msgSend)(ud_cls, sel_registerName("standardUserDefaults"));
    if (!defaults) return false;
    Class str_cls = objc_getClass("NSString");
    id key = ((id (*)(Class, SEL, const char *))objc_msgSend)(str_cls, sel_registerName("stringWithUTF8String:"), "AppleInterfaceStyle");
    id val = ((id (*)(id, SEL, id))objc_msgSend)(defaults, sel_registerName("stringForKey:"), key);
    if (!val) return false;
    const char *utf8 = ((const char *(*)(id, SEL))objc_msgSend)(val, sel_registerName("UTF8String"));
    if (!utf8) return false;
    return utf8[0] == 'D' && utf8[1] == 'a' && utf8[2] == 'r' && utf8[3] == 'k';
}

static void pollyapp_apply_window_theme(int mode) {
    // mode: 0 = system, 1 = light, 2 = dark
    id app = pollyapp_nsapp();
    if (!app) return;
    id appearance = NULL;
    if (mode == 1 || mode == 2) {
        Class ap_cls = objc_getClass("NSAppearance");
        Class str_cls = objc_getClass("NSString");
        const char *name = (mode == 2) ? "NSAppearanceNameDarkAqua" : "NSAppearanceNameAqua";
        id ns_name = ((id (*)(Class, SEL, const char *))objc_msgSend)(str_cls, sel_registerName("stringWithUTF8String:"), name);
        appearance = ((id (*)(Class, SEL, id))objc_msgSend)(ap_cls, sel_registerName("appearanceNamed:"), ns_name);
    }
    ((void (*)(id, SEL, id))objc_msgSend)(app, sel_registerName("setAppearance:"), appearance);
}

static void pollyapp_mark_status_bar_template(void) {
    id app = pollyapp_nsapp();
    if (!app) return;
    id windows = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
    if (!windows) return;
    unsigned long count = ((unsigned long (*)(id, SEL))objc_msgSend)(windows, sel_registerName("count"));
    Class btn_cls = objc_getClass("NSStatusBarButton");
    if (!btn_cls) return;
    for (unsigned long i = 0; i < count; i++) {
        id win = ((id (*)(id, SEL, unsigned long))objc_msgSend)(windows, sel_registerName("objectAtIndex:"), i);
        if (!win) continue;
        id content = ((id (*)(id, SEL))objc_msgSend)(win, sel_registerName("contentView"));
        if (!content) continue;
        id subviews = ((id (*)(id, SEL))objc_msgSend)(content, sel_registerName("subviews"));
        if (!subviews) continue;
        unsigned long sc = ((unsigned long (*)(id, SEL))objc_msgSend)(subviews, sel_registerName("count"));
        for (unsigned long j = 0; j < sc; j++) {
            id v = ((id (*)(id, SEL, unsigned long))objc_msgSend)(subviews, sel_registerName("objectAtIndex:"), j);
            if (!v) continue;
            bool is_btn = ((bool (*)(id, SEL, Class))objc_msgSend)(v, sel_registerName("isKindOfClass:"), btn_cls);
            if (is_btn) {
                id img = ((id (*)(id, SEL))objc_msgSend)(v, sel_registerName("image"));
                if (img) {
                    ((void (*)(id, SEL, bool))objc_msgSend)(img, sel_registerName("setTemplate:"), true);
                    ((void (*)(id, SEL, id))objc_msgSend)(v, sel_registerName("setImage:"), img);
                }
            }
        }
    }
}

#endif
#endif
