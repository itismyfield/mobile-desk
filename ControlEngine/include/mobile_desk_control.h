#ifndef MOBILE_DESK_CONTROL_H
#define MOBILE_DESK_CONTROL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MD_CONTROL_ABI_VERSION 1u
#define MD_CONTROL_NO_SOCKET (-1)

typedef int32_t md_control_status;
enum {
    MD_CONTROL_OK = 0,
    MD_CONTROL_INVALID_REQUEST = 1,
    MD_CONTROL_UNSUPPORTED = 2,
    MD_CONTROL_BLOCKED = 3,
    MD_CONTROL_CANCELLED = 4,
    MD_CONTROL_EXPIRED = 5,
    MD_CONTROL_TRANSPORT_ERROR = 6,
    MD_CONTROL_TRUST_REJECTED = 7,
    MD_CONTROL_IDENTITY_UNVERIFIED = 8,
    MD_CONTROL_IDENTITY_MISMATCH = 9,
    MD_CONTROL_PROTOCOL_ERROR = 10,
    MD_CONTROL_INTERNAL_ERROR = 11,
    MD_CONTROL_TEXT_UNCONFIRMED = 12,
    MD_CONTROL_NAME_NOT_UNIQUE = 13
};

typedef int32_t md_control_delivery;
enum {
    MD_CONTROL_NOT_SENT = 0,
    MD_CONTROL_ACCEPTED = 1,
    MD_CONTROL_FAILED = 2,
    MD_CONTROL_UNCERTAIN = 3,
    MD_CONTROL_SUBMITTED = 4
};

typedef uint32_t md_control_kind;
enum {
    MD_CONTROL_ENROLL = 1,
    MD_CONTROL_IDENTIFY = 2,
    MD_CONTROL_CONNECT = 3,
    MD_CONTROL_OBSERVE = 4,
    MD_CONTROL_RUN_STEP = 5,
    MD_CONTROL_CLOSE = 6,
    MD_CONTROL_ATTACH = 7
};

typedef uint32_t md_control_stage;
enum {
    MD_CONTROL_STAGE_NONE = 0,
    MD_CONTROL_STAGE_IDENTIFY = 1,
    MD_CONTROL_STAGE_TRUST = 2,
    MD_CONTROL_STAGE_PEER_IDENTITY = 3,
    MD_CONTROL_STAGE_FOLLOW_UP = 4,
    MD_CONTROL_STAGE_SECURE_TUNNEL = 5,
    MD_CONTROL_STAGE_SERVICE_DISCOVERY = 6,
    MD_CONTROL_STAGE_SERVICE = 7,
    MD_CONTROL_STAGE_INPUT = 8
};

typedef uint32_t md_control_event_kind;
enum {
    MD_CONTROL_EVENT_SETUP_CODE = 1,
    MD_CONTROL_EVENT_FOLLOW_UP_PORT = 2
};

typedef struct md_control_operation md_control_operation;

typedef struct {
    uint8_t bytes[16];
} md_control_uuid;

typedef struct {
    const uint8_t *data;
    size_t length;
} md_control_bytes;

typedef struct {
    uint32_t abi_version;
    uint32_t struct_size;
    md_control_kind kind;
    int32_t socket_fd;
    md_control_uuid operation_id;
    md_control_uuid connection_generation;
    md_control_uuid grant_id;
    md_control_uuid step_id;
    uint64_t screen_revision;
    uint64_t remaining_ns;
    md_control_bytes trust_record;
    md_control_bytes input;
} md_control_request;

typedef struct {
    md_control_event_kind kind;
    uint16_t service_port;
    uint16_t reserved;
    md_control_uuid operation_id;
    md_control_uuid authentication_generation;
    md_control_bytes payload;
} md_control_event;

typedef struct {
    md_control_status status;
    md_control_delivery delivery;
    md_control_stage stage;
    uint32_t accepted_count;
    md_control_uuid operation_id;
    md_control_uuid step_id;
    md_control_bytes result;
} md_control_completion;

typedef void (*md_control_event_callback)(void *context, const md_control_event *event);
typedef void (*md_control_completion_callback)(void *context, const md_control_completion *completion);

uint32_t md_control_abi_version(void);

md_control_status md_control_start(
    const md_control_request *request,
    md_control_event_callback on_event,
    md_control_completion_callback on_completion,
    void *context,
    md_control_operation **out_operation);

md_control_status md_control_supply_socket(
    md_control_operation *operation,
    const md_control_uuid *authentication_generation,
    uint16_t service_port,
    int32_t socket_fd);

void md_control_cancel(md_control_operation *operation);

void md_control_release(md_control_operation *operation);

typedef struct {
    uint8_t *data;
    size_t length;
} md_control_owned_bytes;

md_control_status md_control_prepare_enrollment(
    const md_control_uuid *operation_id,
    const char *host_name,
    const char *model_name,
    uint64_t remaining_ns,
    md_control_owned_bytes *out_instance_name,
    md_control_owned_bytes *out_txt_record);

void md_control_free_bytes(md_control_owned_bytes bytes);

#ifdef __cplusplus
}
#endif

#endif
