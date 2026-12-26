#define __STDC_WANT_LIB_EXT1__ 1
#include "SeedBridge.h"
#include "English.h"
#include <CommonCrypto/CommonCryptoError.h>
#include <CommonCrypto/CommonKeyDerivation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <polyseed.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

void plover_wipe(void *memory, size_t length) {
    (void)memset_s(memory, length, 0, length);
}

// The library takes a void-returning callback. Track success on the calling
// thread so a failed system call can never be treated as a valid key.
static _Thread_local bool derived;
static void derive(const uint8_t *password, size_t password_length,
                   const uint8_t *salt, size_t salt_length, uint64_t rounds,
                   uint8_t *key, size_t key_length) {
    derived = rounds <= UINT32_MAX &&
        CCKeyDerivationPBKDF(kCCPBKDF2, (const char *)password, password_length,
                              salt, salt_length, kCCPRFHmacAlgSHA256,
                              (uint32_t)rounds, key, key_length) == kCCSuccess;
}

static size_t normalize(const char *input, char *result, CFStringNormalizationForm form) {
    CFStringRef source = CFStringCreateWithCString(NULL, input, kCFStringEncodingUTF8);
    result[0] = 0;
    if (!source) return 0;
    CFMutableStringRef normalized = CFStringCreateMutableCopy(NULL, 0, source);
    CFRelease(source);
    if (!normalized) return 0;
    CFStringNormalize(normalized, form);
    if (!CFStringGetCString(normalized, result, POLYSEED_STR_SIZE, kCFStringEncodingUTF8)) {
        result[0] = 0;
    }
    CFRelease(normalized);
    return strlen(result);
}

static size_t nfc(const char *input, polyseed_str output) {
    return normalize(input, output, kCFStringNormalizationFormC);
}

static size_t nfkd(const char *input, polyseed_str output) {
    return normalize(input, output, kCFStringNormalizationFormKD);
}

static void configure(void) {
    const polyseed_dependency dependencies = {
        .randbytes = arc4random_buf,
        .pbkdf2_sha256 = derive,
        .memzero = plover_wipe,
        .u8_nfc = nfc,
        .u8_nfkd = nfkd,
    };
    polyseed_inject(&dependencies);
}

// English-only adaptation of Monero v0.18.5.5 ElectrumWords::bytes_to_words
// and create_checksum_index in src/mnemonics/electrum-words.cpp.
// Copyright (c) 2014-2022, The Monero Project. See ThirdParty/monero/LICENSE.
// Preserve all 32 bytes exactly. Wallet RPC handles any seed offset and the
// subsequent key reduction, in the same order as Feather's wallet backend.
static bool encode(const uint8_t key[32], char *out, size_t capacity) {
    enum { count = sizeof(english) / sizeof(english[0]) };
    _Static_assert(count == 1626, "Unexpected English word list length");
    uint32_t indices[24];
    uLong checksum = crc32(0, Z_NULL, 0);
    for (unsigned i = 0; i < 8; ++i) {
        uint32_t value;
        memcpy(&value, key + i * 4, sizeof(value));
        value = CFSwapInt32LittleToHost(value);
        uint32_t previous = 0;
        for (unsigned j = 0; j < 3; ++j) {
            previous = (previous + value % count) % count;
            indices[i * 3 + j] = previous;
            checksum = crc32(checksum, (const Bytef *)english[previous], 3);
            value /= count;
        }
    }
    size_t used = 0;
    for (unsigned i = 0; i < 25; ++i) {
        const char *word = english[indices[i == 24 ? checksum % 24 : i]];
        size_t length = strlen(word);
        if (length + 1 > capacity - used) {
            plover_wipe(out, capacity);
            plover_wipe(indices, sizeof(indices));
            return false;
        }
        memcpy(out + used, word, length);
        used += length;
        out[used++] = i == 24 ? '\0' : ' ';
    }
    plover_wipe(indices, sizeof(indices));
    return true;
}

plover_seed_status plover_recovery_phrase(const char *input, char *mnemonic,
                                         size_t capacity, uint64_t *birthday) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    if (pthread_once(&once, configure) != 0) return PLOVER_SEED_FAILED;
    if (!input || !mnemonic || !birthday || capacity < PLOVER_PHRASE_CAPACITY ||
        strnlen(input, POLYSEED_STR_SIZE) == POLYSEED_STR_SIZE) {
        return PLOVER_SEED_INVALID;
    }
    polyseed_data *seed = NULL;
    if (polyseed_decode(input, POLYSEED_MONERO, NULL, &seed) != POLYSEED_OK)
        return PLOVER_SEED_INVALID;
    if (polyseed_is_encrypted(seed)) {
        polyseed_free(seed);
        return PLOVER_SEED_ENCRYPTED;
    }
    uint8_t key[32] = {0};
    *birthday = polyseed_get_birthday(seed);
    derived = false;
    polyseed_keygen(seed, POLYSEED_MONERO, sizeof(key), key);
    polyseed_free(seed);
    bool success = derived && encode(key, mnemonic, capacity);
    plover_wipe(key, sizeof(key));
    return success ? PLOVER_SEED_VALID : PLOVER_SEED_FAILED;
}
