#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// A synchronous, local-only HTTPS POST. The caller owns the buffers and context
// until this returns. The callbacks are invoked on the calling thread.
bool wallet_transport_post(
    uint16_t port,
    const char *username,
    const char *password,
    const char *pinned_key,
    const char *certificate_pem,
    const uint8_t *body, size_t length, long timeout_seconds,
    bool (*cancelled)(void *context),
    bool (*receive)(void *context, const uint8_t *bytes, size_t count),
    void *context);
