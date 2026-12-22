//
//  macadi_core.h
//  AnisetteKit
//
//  C bridge for Apple's macOS x86_64 CoreADI running under Unicorn.
//

#ifndef MACADI_CORE_H
#define MACADI_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct macadi_handle macadi_handle;

void macadi_free(void *ptr);

// Opens an in-memory CoreADI image. `dispatch_offset` is the file offset of _vdfut768ig in the
// exact build identified by the caller. On failure, *out_handle is NULL and *out_error (when
// non-NULL) receives an allocated UTF-8 message that must be released with macadi_free().
int32_t macadi_open(
    const uint8_t *image,
    size_t image_len,
    uint64_t dispatch_offset,
    macadi_handle **out_handle,
    char **out_error
);

void macadi_close(macadi_handle *handle);

int32_t macadi_set_host_uuid(
    macadi_handle *handle,
    const uint8_t uuid[16],
    char **out_error
);

int32_t macadi_store_put(
    macadi_handle *handle,
    const char *name,
    const uint8_t *data,
    size_t data_len,
    char **out_error
);

// Returns {"files":[{"name":"...","data":"<base64>"},...]}.
int32_t macadi_store_files_json(
    macadi_handle *handle,
    char **out_json,
    char **out_error
);

// Returns {"mid":"<base64>","otp":"<base64>","routing":"<decimal>"}.
int32_t macadi_headers_json(
    macadi_handle *handle,
    int64_t ds_id,
    char **out_json,
    char **out_error
);

// Returns {"cpim":"<base64>","session":<uint32>}.
int32_t macadi_provisioning_begin_json(
    macadi_handle *handle,
    int64_t ds_id,
    const uint8_t *spim,
    size_t spim_len,
    char **out_json,
    char **out_error
);

int32_t macadi_provisioning_finish(
    macadi_handle *handle,
    int64_t ds_id,
    uint32_t session,
    const uint8_t *ptm,
    size_t ptm_len,
    const uint8_t *tk,
    size_t tk_len,
    uint64_t routing,
    char **out_error
);

int32_t macadi_provisioning_end(
    macadi_handle *handle,
    int64_t ds_id,
    uint32_t session,
    const uint8_t *ptm,
    size_t ptm_len,
    const uint8_t *tk,
    size_t tk_len,
    char **out_error
);

int32_t macadi_session_destroy(
    macadi_handle *handle,
    uint32_t session,
    char **out_error
);

// Returns {"mid":"<base64>","srm":"<base64>"}.
int32_t macadi_sync_json(
    macadi_handle *handle,
    int64_t ds_id,
    const uint8_t *sim,
    size_t sim_len,
    char **out_json,
    char **out_error
);

int32_t macadi_update_routing(
    macadi_handle *handle,
    int64_t ds_id,
    uint64_t routing,
    char **out_error
);

// Decompresses one gzip member. `max_output` bounds resident memory. On success, *out_data is
// allocated with malloc() and must be released with macadi_free().
int32_t macadi_gunzip(
    const uint8_t *source,
    size_t source_len,
    size_t max_output,
    uint8_t **out_data,
    size_t *out_len,
    char **out_error
);

#ifdef __cplusplus
}
#endif

#endif /* MACADI_CORE_H */
