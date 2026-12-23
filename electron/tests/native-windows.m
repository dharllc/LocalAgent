#import <AppKit/AppKit.h>
#include <node_api.h>

// Keep a record even if a panel came and went between assertions. Only observe
// this process. A nonactivating panel can take keys without activating the app.
static bool usedDesktop;
static napi_value desktopUsed(napi_env env, napi_callback_info info) {
    napi_value result;
    napi_get_boolean(env, usedDesktop || NSApp.active, &result);
    return result;
}

// The titles of the app's visible windows, whoever made them: Electron's, and the ones
// the Swift bridge opens itself, which Electron does not know about. A test tells from
// this that a window exists once and was not also opened natively.
static napi_value visibleTitles(napi_env env, napi_callback_info info) {
    napi_value titles;
    napi_create_array(env, &titles);
    uint32_t count = 0;
    for (NSWindow *window in NSApp.windows) {
        if (!window.visible || [window isKindOfClass:NSPanel.class]) continue;
        napi_value title;
        napi_create_string_utf8(env, window.title.UTF8String, NAPI_AUTO_LENGTH, &title);
        napi_set_element(env, titles, count++, title);
    }
    return titles;
}

NAPI_MODULE_INIT() {
    usedDesktop = NSApp.active;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSString *name in @[NSApplicationDidBecomeActiveNotification, NSWindowDidBecomeKeyNotification]) {
        [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
            usedDesktop = true;
        }];
    }
    [center addObserverForName:NSWindowDidChangeOcclusionStateNotification object:nil queue:nil
                    usingBlock:^(NSNotification *note) {
        NSWindow *window = note.object;
        if (window.visible && (window.occlusionState & NSWindowOcclusionStateVisible)) usedDesktop = true;
    }];
    napi_value titles, used;
    napi_create_function(env, "desktopUsed", NAPI_AUTO_LENGTH, desktopUsed, NULL, &used);
    napi_set_named_property(env, exports, "desktopUsed", used);
    napi_create_function(env, "visibleTitles", NAPI_AUTO_LENGTH, visibleTitles, NULL, &titles);
    napi_set_named_property(env, exports, "visibleTitles", titles);
    return exports;
}
