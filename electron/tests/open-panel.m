#import <AppKit/AppKit.h>
#include <node_api.h>

// Inspect the disposable app's own windows to verify a real picker stays on screen.
static napi_value openPanelKind(napi_env env, napi_callback_info info) {
    napi_value result;
    for (NSWindow *window in NSApp.windows) {
        if ([window isKindOfClass:NSOpenPanel.class] && window.visible) {
            NSOpenPanel *panel = (NSOpenPanel *)window;
            napi_create_string_utf8(env, panel.canChooseDirectories ? "folder" : "files", NAPI_AUTO_LENGTH, &result);
            return result;
        }
    }
    napi_get_null(env, &result);
    return result;
}

NAPI_MODULE_INIT() {
    napi_value inspect;
    napi_create_function(env, "openPanelKind", NAPI_AUTO_LENGTH, openPanelKind, NULL, &inspect);
    return inspect;
}
