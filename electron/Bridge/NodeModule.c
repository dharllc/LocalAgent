// Only the Electron main process loads this module. V8 values never cross into Swift.
// Results and unsolicited events return through Node's event loop, also when a Swift
// continuation finishes outside the JS call that started it.
#define NAPI_VERSION 8
#include <node_api.h>
#include <stdlib.h>
#include <string.h>

extern void local_agent_request(const char *json);
static napi_threadsafe_function receiver = NULL;

void local_agent_emit(const char *json) {
    if (receiver == NULL) return;
    char *copy = strdup(json);
    if (copy && napi_call_threadsafe_function(receiver, copy, napi_tsfn_nonblocking) != napi_ok) {
        free(copy);
    }
}

static void deliver(napi_env env, napi_value listener, void *context, void *data) {
    (void)context;
    if (env && listener) {
        napi_value message, global;
        if (napi_create_string_utf8(env, data, NAPI_AUTO_LENGTH, &message) == napi_ok &&
            napi_get_undefined(env, &global) == napi_ok) {
            napi_call_function(env, global, listener, 1, &message, NULL);
        }
    }
    free(data);
}

static void cleanup(void *unused) {
    (void)unused;
    if (receiver) {
        napi_release_threadsafe_function(receiver, napi_tsfn_abort);
        receiver = NULL;
    }
}

static napi_value listen(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value callback, label, result;
    napi_valuetype type;
    if (receiver || napi_get_cb_info(env, info, &argc, &callback, NULL, NULL) != napi_ok ||
        argc != 1 || napi_typeof(env, callback, &type) != napi_ok || type != napi_function ||
        napi_create_string_utf8(env, "LocalAgent state", NAPI_AUTO_LENGTH, &label) != napi_ok ||
        napi_create_threadsafe_function(env, callback, NULL, label, 0, 1, NULL, NULL, NULL,
                                        deliver, &receiver) != napi_ok) {
        napi_throw_error(env, NULL, "Could not connect the local app service.");
        return NULL;
    }
    napi_unref_threadsafe_function(env, receiver);
    napi_add_env_cleanup_hook(env, cleanup, NULL);
    napi_get_undefined(env, &result);
    return result;
}

static napi_value request(napi_env env, napi_callback_info info) {
    size_t argc = 1, length = 0;
    napi_value value, result;
    if (!receiver || napi_get_cb_info(env, info, &argc, &value, NULL, NULL) != napi_ok ||
        argc != 1 || napi_get_value_string_utf8(env, value, NULL, 0, &length) != napi_ok) {
        napi_throw_type_error(env, NULL, "Invalid local app request.");
        return NULL;
    }
    char *json = malloc(length + 1);
    if (!json || napi_get_value_string_utf8(env, value, json, length + 1, &length) != napi_ok) {
        free(json);
        napi_throw_error(env, NULL, "Could not read the local app request.");
        return NULL;
    }
    local_agent_request(json);
    free(json);
    napi_get_undefined(env, &result);
    return result;
}

static napi_value init(napi_env env, napi_value exports) {
    const napi_property_descriptor api[] = {
        {"listen", NULL, listen, NULL, NULL, NULL, napi_default, NULL},
        {"request", NULL, request, NULL, NULL, NULL, napi_default, NULL}
    };
    if (napi_define_properties(env, exports, 2, api) != napi_ok) return NULL;
    return exports;
}
NAPI_MODULE(localagent, init)
