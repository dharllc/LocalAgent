#import <AppKit/AppKit.h>
#include <node_api.h>

// Whether a save panel, which is not an open panel, is on screen.
static napi_value savePanelVisible(napi_env env, napi_callback_info info) {
    bool visible = false;
    for (NSWindow *window in NSApp.windows) {
        if ([window isKindOfClass:NSSavePanel.class] && ![window isKindOfClass:NSOpenPanel.class] && window.visible) {
            visible = true;
        }
    }
    napi_value result;
    napi_get_boolean(env, visible, &result);
    return result;
}

// The pasteboard named by the first argument: the one the packaged app copies to in place of
// the Mac's clipboard, which a test never reads or writes (`start({ pasteboard })`).
static NSPasteboard *namedPasteboard(napi_env env, napi_callback_info info) {
    size_t count = 1;
    napi_value arguments[1];
    napi_get_cb_info(env, info, &count, arguments, NULL, NULL);
    char name[256] = {0};
    size_t length = 0;
    napi_get_value_string_utf8(env, arguments[0], name, sizeof name, &length);
    return [NSPasteboard pasteboardWithName:[NSString stringWithUTF8String:name]];
}

// The text on the named pasteboard, or null.
static napi_value pasteboardText(napi_env env, napi_callback_info info) {
    napi_value result;
    @autoreleasepool {
        NSString *text = [namedPasteboard(env, info) stringForType:NSPasteboardTypeString];
        if (text) {
            napi_create_string_utf8(env, text.UTF8String, [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding], &result);
        } else {
            napi_get_null(env, &result);
        }
    }
    return result;
}

// Empties the named pasteboard.
static napi_value clearPasteboard(napi_env env, napi_callback_info info) {
    @autoreleasepool {
        [namedPasteboard(env, info) clearContents];
    }
    napi_value result;
    napi_get_undefined(env, &result);
    return result;
}

// Gives the named pasteboard back to the system, once a test is done with it.
static napi_value releasePasteboard(napi_env env, napi_callback_info info) {
    @autoreleasepool {
        [namedPasteboard(env, info) releaseGlobally];
    }
    napi_value result;
    napi_get_undefined(env, &result);
    return result;
}

NAPI_MODULE_INIT() {
    napi_value save, text, clear, release;
    napi_create_function(env, "savePanelVisible", NAPI_AUTO_LENGTH, savePanelVisible, NULL, &save);
    napi_create_function(env, "pasteboardText", NAPI_AUTO_LENGTH, pasteboardText, NULL, &text);
    napi_create_function(env, "clearPasteboard", NAPI_AUTO_LENGTH, clearPasteboard, NULL, &clear);
    napi_create_function(env, "releasePasteboard", NAPI_AUTO_LENGTH, releasePasteboard, NULL, &release);
    napi_set_named_property(env, exports, "savePanelVisible", save);
    napi_set_named_property(env, exports, "pasteboardText", text);
    napi_set_named_property(env, exports, "clearPasteboard", clear);
    napi_set_named_property(env, exports, "releasePasteboard", release);
    return exports;
}
