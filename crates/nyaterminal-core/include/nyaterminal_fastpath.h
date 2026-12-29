#ifndef NYATERMINAL_FASTPATH_H
#define NYATERMINAL_FASTPATH_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*nyaterminal_on_bytes_fn)(
    void *ctx,
    const uint8_t *ptr,
    size_t len,
    bool is_snapshot,
    bool resync,
    uint64_t epoch,
    uint64_t seq
);

typedef void (*nyaterminal_on_resize_fn)(
    void *ctx,
    uint16_t cols,
    uint16_t rows,
    const char *controller_utf8
);

typedef void (*nyaterminal_on_closed_fn)(
    void *ctx,
    int32_t exit_code
);

typedef void (*nyaterminal_on_disconnected_fn)(
    void *ctx
);

typedef void (*nyaterminal_on_drop_fn)(
    void *ctx
);

void nyaterminal_register_stream_sink(
    uint64_t stream_token,
    void *ctx,
    nyaterminal_on_bytes_fn on_bytes,
    nyaterminal_on_resize_fn on_resize,
    nyaterminal_on_closed_fn on_closed,
    nyaterminal_on_disconnected_fn on_disconnected,
    nyaterminal_on_drop_fn on_drop
);

void nyaterminal_unregister_stream_sink(uint64_t stream_token);

void nyaterminal_set_stream_paused(uint64_t stream_token, bool paused);

bool nyaterminal_is_stream_alive(uint64_t stream_token);

bool nyaterminal_write_input(
    uint64_t stream_token,
    const uint8_t *ptr,
    size_t len
);

bool nyaterminal_resize_terminal(
    uint64_t stream_token,
    uint16_t cols,
    uint16_t rows,
    bool take_control
);

#ifdef __cplusplus
}
#endif

#endif // NYATERMINAL_FASTPATH_H
