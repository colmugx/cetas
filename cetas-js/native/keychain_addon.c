// Node-API bridge to the macOS file-based Keychain, used by the cetas-js host
// under both Bun and Node. It resolves the small N-API surface at runtime
// instead of linking Node headers, so one prebuilt .node serves every runtime
// and no build-time Node SDK is required.

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "keychain_core.h"

#if defined(_WIN32)
#include <windows.h>
#define CETAS_NAPI_EXPORT __declspec(dllexport)
#define CETAS_NAPI_CALL __cdecl
static void *node_symbol(const char *name) {
    HMODULE module = GetModuleHandleA(0);
    void *proc = module ? (void *)GetProcAddress(module, name) : 0;
    if (proc) return proc;
    module = GetModuleHandleA("node.dll");
    return module ? (void *)GetProcAddress(module, name) : 0;
}
#else
#include <dlfcn.h>
#define CETAS_NAPI_EXPORT __attribute__((visibility("default")))
#define CETAS_NAPI_CALL
static void *node_symbol(const char *name) {
    return dlsym(RTLD_DEFAULT, name);
}
#endif

typedef void *napi_env;
typedef void *napi_value;
typedef void *napi_callback_info;
typedef void *napi_async_work;
typedef void *napi_deferred;
typedef void (CETAS_NAPI_CALL *napi_async_execute_callback)(napi_env, void *);
typedef void (CETAS_NAPI_CALL *napi_async_complete_callback)(napi_env, int, void *);
typedef napi_value (CETAS_NAPI_CALL *napi_callback)(napi_env, napi_callback_info);

#define NAPI_AUTO_LENGTH ((size_t)-1)
#define NAPI_OK 0

typedef struct {
    int (*get_cb_info)(napi_env, napi_callback_info, size_t *, napi_value *,
                       napi_value *, void **);
    int (*get_undefined)(napi_env, napi_value *);
    int (*get_value_string_utf8)(napi_env, napi_value, char *, size_t, size_t *);
    int (*create_string_utf8)(napi_env, const char *, size_t, napi_value *);
    int (*create_function)(napi_env, const char *, size_t, napi_callback,
                           void *, napi_value *);
    int (*set_named_property)(napi_env, napi_value, const char *, napi_value);
    int (*get_boolean)(napi_env, bool, napi_value *);
    int (*create_promise)(napi_env, napi_deferred *, napi_value *);
    int (*resolve_deferred)(napi_env, napi_deferred, napi_value);
    int (*reject_deferred)(napi_env, napi_deferred, napi_value);
    int (*create_error)(napi_env, napi_value, napi_value, napi_value *);
    int (*create_async_work)(napi_env, napi_value, napi_value,
                             napi_async_execute_callback,
                             napi_async_complete_callback, void *,
                             napi_async_work *);
    int (*queue_async_work)(napi_env, napi_async_work);
    int (*delete_async_work)(napi_env, napi_async_work);
} cetas_napi;

typedef struct {
    cetas_napi *api;
    napi_env env;
    napi_deferred deferred;
    napi_async_work work;
    int op; // 0 read, 1 write, 2 delete
    char *service;
    char *account;
    char *record; // write only
    int status;
    char *result; // read result
    size_t result_len;
} cetas_request;

static cetas_napi *load_api(void) {
    cetas_napi *api = (cetas_napi *)calloc(1, sizeof(cetas_napi));
    if (!api) return NULL;
#define LOAD(field, name)                                                        \
    do {                                                                         \
        *(void **)(&api->field) = node_symbol(name);                             \
        if (!api->field) {                                                       \
            free(api);                                                           \
            return NULL;                                                         \
        }                                                                        \
    } while (0)
    LOAD(get_cb_info, "napi_get_cb_info");
    LOAD(get_undefined, "napi_get_undefined");
    LOAD(get_value_string_utf8, "napi_get_value_string_utf8");
    LOAD(create_string_utf8, "napi_create_string_utf8");
    LOAD(create_function, "napi_create_function");
    LOAD(set_named_property, "napi_set_named_property");
    LOAD(get_boolean, "napi_get_boolean");
    LOAD(create_promise, "napi_create_promise");
    LOAD(resolve_deferred, "napi_resolve_deferred");
    LOAD(reject_deferred, "napi_reject_deferred");
    LOAD(create_error, "napi_create_error");
    LOAD(create_async_work, "napi_create_async_work");
    LOAD(queue_async_work, "napi_queue_async_work");
    LOAD(delete_async_work, "napi_delete_async_work");
#undef LOAD
    return api;
}

static cetas_napi *shared_api(void) {
    static cetas_napi *api;
    static int loaded;
    if (!loaded) {
        loaded = 1;
        api = load_api();
    }
    return api;
}

// Copies a JS string into a NUL-terminated UTF-8 buffer. Returns NULL when the
// argument is missing or not a string.
static char *copy_string(cetas_napi *api, napi_env env, napi_value value) {
    size_t len = 0;
    if (!value || api->get_value_string_utf8(env, value, NULL, 0, &len) != NAPI_OK) {
        return NULL;
    }
    char *buffer = (char *)malloc(len + 1);
    if (!buffer) return NULL;
    if (len > 0 &&
        api->get_value_string_utf8(env, value, buffer, len + 1, &len) != NAPI_OK) {
        free(buffer);
        return NULL;
    }
    buffer[len] = '\0';
    return buffer;
}

#if defined(TARGET_OS_OSX) && TARGET_OS_OSX
// UTF-8 C string -> CFString. Embedded NULs are rejected by reference/format
// checks upward, so a plain C string is the right shape here.
static CFStringRef cf_text(const char *value) {
    return CFStringCreateWithCString(NULL, value, kCFStringEncodingUTF8);
}

static void run_request(cetas_request *req) {
    SecKeychainRef keychain = NULL;
    OSStatus status = posoco_kc_user_default_keychain(&keychain);
    CFStringRef service = NULL;
    CFStringRef account = NULL;
    if (status == errSecSuccess) {
        service = cf_text(req->service);
        account = cf_text(req->account);
        if (!service || !account) status = errSecAllocate;
    }
    if (status == errSecSuccess) {
        switch (req->op) {
        case 0: {
            CFDataRef data = NULL;
            status = posoco_kc_read_item(keychain, service, account, &data);
            if (status == errSecSuccess && data) {
                CFIndex len = CFDataGetLength(data);
                if (len < 0 || (uint64_t)len > SIZE_MAX) {
                    status = errSecDecode;
                } else {
                    char *copy = (char *)malloc((size_t)len + 1);
                    if (!copy) {
                        status = errSecAllocate;
                    } else {
                        if (len > 0) CFDataGetBytes(data, CFRangeMake(0, len), (UInt8 *)copy);
                        copy[len] = '\0';
                        req->result = copy;
                        req->result_len = (size_t)len;
                    }
                }
                CFRelease(data);
            }
            break;
        }
        case 1: {
            CFDataRef data = CFDataCreate(NULL, (const UInt8 *)req->record,
                                          (CFIndex)strlen(req->record));
            if (!data) {
                status = errSecAllocate;
            } else {
                status = posoco_kc_write_item(keychain, service, account, data, NULL, NULL);
                CFRelease(data);
            }
            break;
        }
        case 2:
            status = posoco_kc_delete_item(keychain, service, account);
            break;
        default:
            status = errSecParam;
            break;
        }
    }
    if (service) CFRelease(service);
    if (account) CFRelease(account);
    if (keychain) CFRelease(keychain);
    req->status = (int)status;
}
#else
static void run_request(cetas_request *req) {
    req->status = -1; // unsupported platform
}
#endif

static void CETAS_NAPI_CALL execute_work(napi_env env, void *data) {
    (void)env;
    run_request((cetas_request *)data);
}

static void CETAS_NAPI_CALL complete(napi_env env, int status, void *data) {
    (void)status;
    cetas_request *req = (cetas_request *)data;
    cetas_napi *api = req->api;
    napi_value undefined = NULL;
    api->get_undefined(env, &undefined);
    if (req->status == 0 || (req->op == 2 && req->status == -25300) ||
        (req->op == 0 && req->status == -25300)) {
        // read/delete treat "item not found" as a normal empty answer.
        napi_value payload = NULL;
        if (req->result) {
            api->create_string_utf8(env, req->result, req->result_len, &payload);
        }
        if (!payload) api->get_undefined(env, &payload);
        api->resolve_deferred(env, req->deferred, payload);
    } else {
        // The numeric status is all the host needs; credential material never
        // rides an error message.
        char message[64];
        snprintf(message, sizeof(message), "keychain status %d", req->status);
        napi_value text = NULL;
        napi_value error = NULL;
        api->create_string_utf8(env, message, NAPI_AUTO_LENGTH, &text);
        api->create_error(env, NULL, text, &error);
        api->reject_deferred(env, req->deferred, error);
    }
    api->delete_async_work(env, req->work);
    free(req->service);
    free(req->account);
    free(req->record);
    free(req->result);
    free(req);
}

static napi_value CETAS_NAPI_CALL request(napi_env env, napi_callback_info info) {
    cetas_napi *api = shared_api();
    if (!api) return NULL;
    size_t argc = 4;
    napi_value argv[4] = {0};
    api->get_cb_info(env, info, &argc, argv, NULL, NULL);

    cetas_request *req = (cetas_request *)calloc(1, sizeof(cetas_request));
    if (!req) return NULL;
    req->api = api;
    req->env = env;

    char *op = copy_string(api, env, argc > 0 ? argv[0] : NULL);
    req->service = copy_string(api, env, argc > 1 ? argv[1] : NULL);
    req->account = copy_string(api, env, argc > 2 ? argv[2] : NULL);
    req->record = copy_string(api, env, argc > 3 ? argv[3] : NULL);
    if (!op || !req->service || !req->account) {
        free(op);
        free(req->service);
        free(req->account);
        free(req->record);
        free(req);
        napi_value undefined = NULL;
        api->get_undefined(env, &undefined);
        return undefined;
    }
    req->op = strcmp(op, "read") == 0     ? 0
              : strcmp(op, "write") == 0  ? 1
              : strcmp(op, "delete") == 0 ? 2
                                          : -1;
    free(op);
    if (req->op < 0 || (req->op == 1 && !req->record)) {
        napi_value result = NULL;
        api->create_promise(env, &req->deferred, &result);
        napi_value undefined = NULL;
        napi_value text = NULL;
        napi_value error = NULL;
        api->get_undefined(env, &undefined);
        api->create_string_utf8(env, "invalid keychain request", NAPI_AUTO_LENGTH, &text);
        api->create_error(env, undefined, text, &error);
        api->reject_deferred(env, req->deferred, error);
        free(req->service);
        free(req->account);
        free(req->record);
        free(req);
        return result;
    }

    napi_value promise = NULL;
    api->create_promise(env, &req->deferred, &promise);
    napi_value name = NULL;
    api->create_string_utf8(env, "cetasKeychain", NAPI_AUTO_LENGTH, &name);
    if (api->create_async_work(env, NULL, name, execute_work, complete, req,
                               &req->work) != NAPI_OK) {
        free(req->service);
        free(req->account);
        free(req->record);
        free(req);
        return promise;
    }
    api->queue_async_work(env, req->work);
    return promise;
}

static napi_value CETAS_NAPI_CALL available(napi_env env, napi_callback_info info) {
    (void)info;
    cetas_napi *api = shared_api();
    napi_value result = NULL;
#if defined(TARGET_OS_OSX) && TARGET_OS_OSX
    bool supported = true;
#else
    bool supported = false;
#endif
    if (api) api->get_boolean(env, supported, &result);
    return result;
}

CETAS_NAPI_EXPORT napi_value
napi_register_module_v1(napi_env env, napi_value exports) {
    cetas_napi *api = shared_api();
    if (!api) return exports;
    napi_value fn = NULL;
    api->create_function(env, "request", NAPI_AUTO_LENGTH, request, NULL, &fn);
    api->set_named_property(env, exports, "request", fn);
    fn = NULL;
    api->create_function(env, "available", NAPI_AUTO_LENGTH, available, NULL, &fn);
    api->set_named_property(env, exports, "available", fn);
    return exports;
}
