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

// Synchronously probe a catalog onion via the loopback Tor SOCKS listener.
// Only POST /get_info with an empty JSON object is permitted. Receive is
// called once on HTTP 200 with a nonempty, complete body of at most 16 KiB.
bool wallet_node_info(
    uint16_t proxy_port, const char *onion_endpoint, long timeout_seconds,
    bool (*cancelled)(void *context),
    bool (*receive)(void *context, const uint8_t *bytes, size_t count),
    void *context);
