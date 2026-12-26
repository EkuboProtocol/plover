#include "CWalletTransport.h"
#include <arpa/inet.h>
#include <curl/curl.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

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

// The caller picks from the bundled catalog. Recheck Route.validOnion's
// syntax before constructing a URL. Tor authenticates the onion service.
static bool valid_onion_endpoint(const char *endpoint) {
    if (!endpoint) return false;
    size_t length = strnlen(endpoint, 69);
    if (length < 64 || length > 68 || memcmp(endpoint + 56, ".onion:", 7) || endpoint[63] == '0')
        return false;
    for (size_t i = 0; i < 56; ++i) {
        char c = endpoint[i];
        if (!((c >= 'a' && c <= 'z') || (c >= '2' && c <= '7'))) return false;
    }
    unsigned port = 0;
    for (size_t i = 63; i < length; ++i) {
        if (endpoint[i] < '0' || endpoint[i] > '9') return false;
        port = port * 10 + (unsigned)(endpoint[i] - '0');
    }
    return port <= UINT16_MAX;
}

enum { node_info_limit = 16 * 1024 };

struct node_probe {
    struct callbacks callbacks;
    uint16_t proxy_port;
    size_t length;
    uint8_t body[node_info_limit];
};

// Independently enforce the destination at socket creation. Never return a
// socket for any address except this session's numeric IPv4 SOCKS listener.
static curl_socket_t open_node_proxy(void *opaque, curlsocktype purpose, struct curl_sockaddr *address) {
    struct node_probe *probe = opaque;
    struct sockaddr_in peer;
    if (purpose != CURLSOCKTYPE_IPCXN || !address || address->family != AF_INET ||
        address->socktype != SOCK_STREAM || address->addrlen != sizeof(peer) ||
        (address->protocol != 0 && address->protocol != IPPROTO_TCP)) return CURL_SOCKET_BAD;
    memcpy(&peer, &address->addr, sizeof(peer));
    if (peer.sin_family != AF_INET || peer.sin_addr.s_addr != htonl(INADDR_LOOPBACK) ||
        peer.sin_port != htons(probe->proxy_port) || probe->callbacks.cancelled(probe->callbacks.context))
        return CURL_SOCKET_BAD;
    int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) return CURL_SOCKET_BAD;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        close(fd);
        return CURL_SOCKET_BAD;
    }
    return fd;
}

// Enforce the limit even when the peer uses chunked transfer encoding or
// omits Content-Length. Never pass partial or rejected responses to Swift.
static size_t node_data(char *data, size_t size, size_t count, void *opaque) {
    struct node_probe *probe = opaque;
    if (!size || count > (sizeof(probe->body) - probe->length) / size ||
        probe->callbacks.cancelled(probe->callbacks.context)) return 0;
    size_t bytes = size * count;
    memcpy(probe->body + probe->length, data, bytes);
    probe->length += bytes;
    return bytes;
}

bool wallet_node_info(
    uint16_t proxy_port, const char *onion_endpoint, long timeout_seconds,
    bool (*cancelled)(void *), bool (*receive)(void *, const uint8_t *, size_t),
    void *context) {
    if (!proxy_port || !valid_onion_endpoint(onion_endpoint) ||
        timeout_seconds <= 0 || timeout_seconds > LONG_MAX / 1000 ||
        !cancelled || !receive || cancelled(context)) return false;
    if (pthread_once(&once, initialize) || init_result != CURLE_OK) return false;
    char url[96], proxy[40];
    snprintf(url, sizeof(url), "http://%s/get_info", onion_endpoint);
    snprintf(proxy, sizeof(proxy), "socks5h://127.0.0.1:%u", (unsigned)proxy_port);
    struct node_probe probe = { .callbacks = {cancelled, receive, context}, .proxy_port = proxy_port };
    CURL *curl = curl_easy_init();
    if (!curl) return false;
    bool success = false;
    long status = 0;
    struct curl_slist *headers = curl_slist_append(NULL, "Content-Type: application/json");
    if (!headers) goto cleanup;

#define SET(option, value) if (curl_easy_setopt(curl, option, value) != CURLE_OK) goto cleanup
    SET(CURLOPT_URL, url);
    SET(CURLOPT_PROXY, proxy);
    SET(CURLOPT_PROXYTYPE, (long)CURLPROXY_SOCKS5_HOSTNAME);
    // The empty exclusion list overrides NO_PROXY, even when it is "*".
    SET(CURLOPT_NOPROXY, "");
    SET(CURLOPT_SOCKS5_AUTH, (long)CURLAUTH_NONE);
    SET(CURLOPT_PROXYAUTH, (long)CURLAUTH_NONE);
    SET(CURLOPT_HTTPAUTH, (long)CURLAUTH_NONE);
    SET(CURLOPT_NETRC, (long)CURL_NETRC_IGNORED);
    SET(CURLOPT_OPENSOCKETFUNCTION, open_node_proxy);
    SET(CURLOPT_OPENSOCKETDATA, &probe);
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
    SET(CURLOPT_HTTPHEADER, headers);
    SET(CURLOPT_POSTFIELDSIZE, 2L);
    SET(CURLOPT_POSTFIELDS, "{}");
    SET(CURLOPT_TIMEOUT, timeout_seconds);
    SET(CURLOPT_MAXFILESIZE_LARGE, (curl_off_t)node_info_limit);
    SET(CURLOPT_NOPROGRESS, 0L);
    SET(CURLOPT_XFERINFOFUNCTION, progress);
    SET(CURLOPT_XFERINFODATA, &probe.callbacks);
    SET(CURLOPT_WRITEFUNCTION, node_data);
    SET(CURLOPT_WRITEDATA, &probe);
#undef SET

    success = curl_easy_perform(curl) == CURLE_OK
        && curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status) == CURLE_OK
        && status == 200 && probe.length && !cancelled(context)
        && receive(context, probe.body, probe.length);
cleanup:
    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    return success;
}
