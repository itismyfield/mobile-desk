#define _POSIX_C_SOURCE 200809L
#include "mobile_desk_control.h"
#include <assert.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

_Static_assert(sizeof(md_control_request) == 128, "request");
_Static_assert(sizeof(md_control_event) == 56, "event");
_Static_assert(sizeof(md_control_completion) == 64, "completion");
_Static_assert(sizeof(md_control_owned_bytes) == 16, "owned bytes");
_Static_assert(offsetof(md_control_owned_bytes, length) == 8, "length");
_Static_assert(offsetof(md_control_request, trust_record) == 96, "trust");
_Static_assert(offsetof(md_control_request, input) == 112, "input");
_Static_assert(offsetof(md_control_event, payload) == 40, "payload");
_Static_assert(offsetof(md_control_completion, result) == 48, "result");
_Static_assert(MD_CONTROL_NOT_SENT == 0 && MD_CONTROL_ACCEPTED == 1 &&
               MD_CONTROL_FAILED == 2 && MD_CONTROL_UNCERTAIN == 3, "legacy delivery");
_Static_assert(MD_CONTROL_SUBMITTED == 4, "submitted");
_Static_assert(MD_CONTROL_INTERNAL_ERROR == 11 && MD_CONTROL_TEXT_UNCONFIRMED == 12 &&
               MD_CONTROL_NAME_NOT_UNIQUE == 13, "status");
_Static_assert(MD_CONTROL_CLOSE == 6 && MD_CONTROL_ATTACH == 7, "kinds");

typedef struct {
    atomic_int returned;
    atomic_int count;
    md_control_status status;
} state;

static void done(void *ctx, const md_control_completion *result) {
    state *s = ctx;
    assert(atomic_load(&s->returned));
    assert(result->operation_id.bytes[0] == 1);
    assert(result->accepted_count == 0);
    assert(result->result.length == 0 && result->result.data == NULL);
    assert(result->delivery == MD_CONTROL_NOT_SENT);
    s->status = result->status;
    atomic_fetch_add(&s->count, 1);
}

static void check_device_ffi(const md_control_request *req) {
    md_control_owned_bytes name = {0}, txt = {0};
    md_control_status status = md_control_prepare_enrollment(
        &req->operation_id, "test", "model", req->remaining_ns, &name, &txt);
    if (status == MD_CONTROL_OK) {
        assert(name.data && name.length && !memchr(name.data, 0, name.length));
        assert(txt.data && txt.length > 9 && txt.data[0] == 9);
        assert(memcmp(txt.data + 1, "name=test", 9) == 0);
    } else {
        assert(status == MD_CONTROL_UNSUPPORTED);
        assert(!name.data && !name.length && !txt.data && !txt.length);
    }
    md_control_free_bytes(name);
    md_control_free_bytes(txt);
    md_control_free_bytes((md_control_owned_bytes){NULL, 42});
}

int main(void) {
    assert(md_control_abi_version() == MD_CONTROL_ABI_VERSION);
    md_control_cancel(NULL);
    md_control_release(NULL);
    md_control_request req = {0};
    req.kind = MD_CONTROL_OBSERVE;
    req.struct_size = sizeof req;
    req.socket_fd = MD_CONTROL_NO_SOCKET;
    req.operation_id.bytes[0] = 1;
    req.connection_generation.bytes[0] = 2;
    req.grant_id.bytes[0] = 3;
    req.remaining_ns = 2000000000;
    assert(md_control_supply_socket(NULL, NULL, 0, -1) == MD_CONTROL_INVALID_REQUEST);
    check_device_ffi(&req);
    state s = {0};
    md_control_operation *op = NULL;
    assert(md_control_start(&req, NULL, done, &s, &op) == MD_CONTROL_INVALID_REQUEST);
    assert(op == NULL && !atomic_load(&s.count));
    req.abi_version = MD_CONTROL_ABI_VERSION;
    for (int i = 0; i < 2; ++i) {
        atomic_store(&s.returned, 0);
        atomic_store(&s.count, 0);
        char *json = strdup("{\"query\":\"display\"}");
        assert(json != NULL);
        req.input = (md_control_bytes){(const uint8_t *)json, strlen(json)};
        assert(md_control_start(&req, NULL, done, &s, &op) == MD_CONTROL_OK);
        atomic_store(&s.returned, 1);
        assert(op);
        free(json);
        if (i) {
            md_control_cancel(op);
            md_control_cancel(op);
        }
        struct timespec pause = {0, 1000000};
        for (int n = 0; n < 3000 && !atomic_load(&s.count); ++n) nanosleep(&pause, NULL);
        assert(atomic_load(&s.count) == 1);
        assert(s.status == (i ? MD_CONTROL_CANCELLED : MD_CONTROL_BLOCKED));
        nanosleep(&pause, NULL);
        md_control_cancel(op);
        md_control_release(op);
    }
    return 0;
}

