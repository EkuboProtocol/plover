#ifndef PLOVER_SEED_BRIDGE_H
#define PLOVER_SEED_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#define PLOVER_PHRASE_CAPACITY 360
typedef enum {
    PLOVER_SEED_VALID = 0,
    PLOVER_SEED_INVALID,
    PLOVER_SEED_ENCRYPTED,
    PLOVER_SEED_FAILED
} plover_seed_status;

// Decodes and verifies an unencrypted Monero Polyseed. The caller must clear
// the output on success. No raw key is returned to Swift.
plover_seed_status plover_recovery_phrase(const char *input,
                                         char *mnemonic,
                                         size_t capacity,
                                         uint64_t *birthday);
void plover_wipe(void *memory, size_t length);
#endif
