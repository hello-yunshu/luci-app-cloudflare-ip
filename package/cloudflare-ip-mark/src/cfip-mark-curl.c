/*
 * Minimal CFI HTTPS measurement adapter for the SO_MARK prototype.
 * It implements only the arguments emitted by observe.sh, plus --cacert for
 * the isolated test CA. Unknown arguments fail closed with exit 125.
 *
 * CFIP_SO_MARK is required and parsed as a base-0 uint32. 0 means no mark and
 * preserves the ordinary path. Nonzero values are preflighted on a throwaway
 * TCP socket and then applied by libcurl to every measurement connection.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <curl/curl.h>
#include <errno.h>
#include <inttypes.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define WANT_FORMAT "%{http_code},%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total},%{remote_ip}"

static uint32_t mark_value;

static int set_mark(int fd, const char *where) {
    int value = (int)mark_value;
    if (setsockopt(fd, SOL_SOCKET, SO_MARK, &value, sizeof(value)) != 0) {
        fprintf(stderr, "cfip-mark-curl: SO_MARK 0x%" PRIx32 " %s failed: %s\n",
                mark_value, where, strerror(errno));
        return -1;
    }
    return 0;
}

static CURLcode sockopt_cb(void *opaque, curl_socket_t fd, curlsocktype purpose) {
    (void)opaque;
    if (purpose != CURLSOCKTYPE_IPCXN || mark_value == 0)
        return CURL_SOCKOPT_OK;
    return set_mark((int)fd, "socket callback") == 0
        ? CURL_SOCKOPT_OK : CURL_SOCKOPT_ERROR;
}

static int parse_u32(const char *text, uint32_t *out) {
    char *end = NULL;
    unsigned long long value;
    if (!text || !*text) return -1;
    errno = 0;
    value = strtoull(text, &end, 0);
    if (errno || *end || value > INT32_MAX) return -1;
    *out = (uint32_t)value;
    return 0;
}

static int parse_seconds(const char *text, long *milliseconds) {
    char *end = NULL;
    double seconds;
    if (!text || !*text) return -1;
    errno = 0;
    seconds = strtod(text, &end);
    if (errno || *end || seconds <= 0 || seconds > 86400) return -1;
    *milliseconds = (long)(seconds * 1000.0 + 0.5);
    return 0;
}

static int preflight(void) {
    int fd;
    if (mark_value == 0) return 0;
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("cfip-mark-curl: preflight socket");
        return -1;
    }
    if (set_mark(fd, "preflight") != 0) {
        close(fd);
        return -1;
    }
    close(fd);
    return 0;
}

int main(int argc, char **argv) {
    CURL *curl = NULL;
    CURLcode rc;
    FILE *sink = NULL;
    struct curl_slist *resolve = NULL;
    const char *url = NULL, *cacert = NULL;
    const char *mark_env = getenv("CFIP_SO_MARK");
    long connect_ms = 0, total_ms = 0;
    long ip_resolve = CURL_IPRESOLVE_WHATEVER;
    int i = 1, bad = 0, preflight_only = 0, exit_code = 125;

    if (parse_u32(mark_env, &mark_value) != 0) {
        fprintf(stderr, "cfip-mark-curl: CFIP_SO_MARK must be a base-0 uint32\n");
        return 125;
    }

    for (; i < argc; i++) {
        const char *a = argv[i];
        const char *next = (i + 1 < argc) ? argv[i + 1] : NULL;
        if (!strcmp(a, "-q") || !strcmp(a, "-s") || !strcmp(a, "-S") || !strcmp(a, "-sS")) {
            continue;
        } else if (!strcmp(a, "--cfip-preflight") && argc == 2) {
            preflight_only = 1;
        } else if (!strcmp(a, "-4")) {
            ip_resolve = CURL_IPRESOLVE_V4;
        } else if (!strcmp(a, "-6")) {
            ip_resolve = CURL_IPRESOLVE_V6;
        } else if (!strcmp(a, "--noproxy")) {
            if (!next || strcmp(next, "*")) bad = 1; else i++;
        } else if (!strcmp(a, "--connect-timeout")) {
            if (!next || parse_seconds(next, &connect_ms)) bad = 1; else i++;
        } else if (!strcmp(a, "--max-time")) {
            if (!next || parse_seconds(next, &total_ms)) bad = 1; else i++;
        } else if (!strcmp(a, "--resolve")) {
            if (!next) bad = 1;
            else { resolve = curl_slist_append(resolve, next); i++; }
        } else if (!strcmp(a, "--cacert")) {
            if (!next) bad = 1; else { cacert = next; i++; }
        } else if (!strcmp(a, "-o")) {
            if (!next || strcmp(next, "/dev/null")) bad = 1; else i++;
        } else if (!strcmp(a, "-w")) {
            if (!next || strcmp(next, WANT_FORMAT)) bad = 1; else i++;
        } else if (a[0] == '-') {
            fprintf(stderr, "cfip-mark-curl: unsupported argument: %s\n", a);
            bad = 1;
        } else if (url) {
            bad = 1;
        } else {
            url = a;
        }
        if (bad) break;
    }
    if (bad || (!preflight_only && (!url || strncmp(url, "https://", 8) || !resolve ||
        connect_ms <= 0 || total_ms <= 0)) || (preflight_only && (url || resolve))) {
        fprintf(stderr, "usage: CFIP_SO_MARK=0x2a cfip-mark-curl [-4|-6] "
                "--resolve HOST:443:IP --connect-timeout S --max-time S "
                "--noproxy '*' -o /dev/null -w '%s' URL\n", WANT_FORMAT);
        curl_slist_free_all(resolve);
        return 125;
    }
    if (preflight() != 0) {
        curl_slist_free_all(resolve);
        return 125;
    }
    if (preflight_only) {
        curl_slist_free_all(resolve);
        return 0;
    }

    curl_global_init(CURL_GLOBAL_DEFAULT);
    curl = curl_easy_init();
    if (!curl) {
        curl_slist_free_all(resolve);
        curl_global_cleanup();
        return 125;
    }
    curl_easy_setopt(curl, CURLOPT_URL, url);
    curl_easy_setopt(curl, CURLOPT_RESOLVE, resolve);
    curl_easy_setopt(curl, CURLOPT_NOPROXY, "*");
    curl_easy_setopt(curl, CURLOPT_IPRESOLVE, ip_resolve);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT_MS, connect_ms);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, total_ms);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, fwrite);
    /* Use a sink for the body while retaining stdout for -w metrics. */
    sink = fopen("/dev/null", "w");
    if (!sink) {
        rc = CURLE_WRITE_ERROR;
        goto out;
    }
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, sink);
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, 1L);
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, 2L);
    if (cacert) curl_easy_setopt(curl, CURLOPT_CAINFO, cacert);
    curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 0L);
    curl_easy_setopt(curl, CURLOPT_SOCKOPTFUNCTION, sockopt_cb);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);

    rc = curl_easy_perform(curl);
    {
        long code = 0;
        double connect = 0, appconnect = 0, starttransfer = 0, total = 0;
        char *remote = "";
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &code);
        curl_easy_getinfo(curl, CURLINFO_CONNECT_TIME, &connect);
        curl_easy_getinfo(curl, CURLINFO_APPCONNECT_TIME, &appconnect);
        curl_easy_getinfo(curl, CURLINFO_STARTTRANSFER_TIME, &starttransfer);
        curl_easy_getinfo(curl, CURLINFO_TOTAL_TIME, &total);
        curl_easy_getinfo(curl, CURLINFO_PRIMARY_IP, &remote);
        printf("%ld,%.6f,%.6f,%.6f,%.6f,%s", code, connect, appconnect,
               starttransfer, total, remote ? remote : "");
    }
    if (rc != CURLE_OK) {
        fprintf(stderr, "cfip-mark-curl: curl: %s\n", curl_easy_strerror(rc));
        exit_code = (int)rc;
    } else {
        exit_code = 0;
    }

out:
    if (curl) curl_easy_cleanup(curl);
    if (sink) fclose(sink);
    curl_slist_free_all(resolve);
    curl_global_cleanup();
    return exit_code;
}
