#include "CWalletTransport.h"
#include <curl/curl.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>

static pthread_once_t once = PTHREAD_ONCE_INIT;
static CURLcode init_result;
static void initialize(void) {
    init_result = curl_global_init(CURL_GLOBAL_DEFAULT);
}

struct callbacks {
    bool (*cancelled)(void *);
    bool (*receive)(void *, const uint8_t *, size_t);
    void *context;
};

static size_t write_data(char *data, size_t size, size_t count, void *opaque) {
    struct callbacks *callbacks = opaque;
    if (size && count > SIZE_MAX / size) return 0;
    size_t bytes = count * size;
    return callbacks->receive(callbacks->context, (const uint8_t *)data, bytes) ? bytes : 0;
}

static int progress(void *opaque, curl_off_t total, curl_off_t done, curl_off_t upload, curl_off_t sent) {
    (void)total; (void)done; (void)upload; (void)sent;
    struct callbacks *callbacks = opaque;
    return callbacks->cancelled(callbacks->context);
}

// libcurl keeps Monero's Digest challenge and response on the same socket.
// A fresh handle isolates auth state and prevents reuse of stale connections.
bool wallet_transport_post(
    uint16_t port, const char *username, const char *password,
    const char *pinned_key, const char *certificate_pem,
    const uint8_t *body, size_t length, long timeout_seconds,
    bool (*cancelled)(void *), bool (*receive)(void *, const uint8_t *, size_t),
    void *context) {
    if (pthread_once(&once, initialize) || init_result != CURLE_OK) return false;
    if (!port || !length || !*username || !*password || !*pinned_key || !*certificate_pem || cancelled(context))
        return false;
    CURL *curl = curl_easy_init();
    if (!curl) return false;
    char url[64];
    snprintf(url, sizeof(url), "https://127.0.0.1:%u/json_rpc", (unsigned)port);
    bool success = false;
    long status = 0;
    struct callbacks callbacks = {cancelled, receive, context};
    struct curl_blob certificate = {(void *)certificate_pem, strlen(certificate_pem), CURL_BLOB_NOCOPY};
    struct curl_slist *headers = curl_slist_append(NULL, "Content-Type: application/json");
    if (!headers) goto cleanup;

#define SET(option, value) if (curl_easy_setopt(curl, option, value) != CURLE_OK) goto cleanup
    SET(CURLOPT_URL, url);
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
    SET(CURLOPT_SSLVERSION, (long)CURL_SSLVERSION_TLSv1_2);
    SET(CURLOPT_SSL_VERIFYHOST, 2L);
    SET(CURLOPT_SSL_VERIFYPEER, 1L);
    SET(CURLOPT_CAINFO_BLOB, &certificate);
    SET(CURLOPT_PINNEDPUBLICKEY, pinned_key);
    SET(CURLOPT_HTTPAUTH, (long)CURLAUTH_DIGEST);
    SET(CURLOPT_USERNAME, username);
    SET(CURLOPT_PASSWORD, password);
    SET(CURLOPT_HTTPHEADER, headers);
    SET(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)length);
    SET(CURLOPT_POSTFIELDS, body);
    // Monero serves requests and background block batches on the same thread.
    // TLS negotiation can be queued behind a slow Tor read. A short timeout
    // is appropriate only for the initial get_version readiness probe.
    SET(CURLOPT_CONNECTTIMEOUT, timeout_seconds < 360 ? timeout_seconds : 360L);
    SET(CURLOPT_TIMEOUT, timeout_seconds);
    SET(CURLOPT_NOPROGRESS, 0L);
    SET(CURLOPT_XFERINFOFUNCTION, progress);
    SET(CURLOPT_XFERINFODATA, &callbacks);
    SET(CURLOPT_WRITEFUNCTION, write_data);
    SET(CURLOPT_WRITEDATA, &callbacks);
#undef SET

    success = curl_easy_perform(curl) == CURLE_OK
        && curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status) == CURLE_OK
        && status == 200;
cleanup:
    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    return success;
}
