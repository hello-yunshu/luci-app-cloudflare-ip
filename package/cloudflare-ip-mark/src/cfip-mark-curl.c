/*
 * Restricted CFI measurement adapter for the SO_MARK prototype.
 *
 * It implements the arguments emitted by observe.sh and the generic
 * validation probe library, plus --cacert for the isolated test CA. Unknown
 * arguments fail closed with exit 125.
 *
 * CFIP_SO_MARK is required and parsed as a base-0 uint32. 0 means no mark and
 * preserves the ordinary path. Nonzero values are preflighted on a throwaway
 * TCP socket and then applied by libcurl to every measurement connection.
 * Credentials are read from the environment named by --auth-env so that
 * passwords never appear in process arguments.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <curl/curl.h>
#include <errno.h>
#include <inttypes.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

#define WANT_FORMAT_LEGACY "%{http_code},%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total},%{remote_ip}"
#define WANT_FORMAT_GENERIC WANT_FORMAT_LEGACY ",%{http_version}"

struct header_ctx {
    FILE *file;
    int status_code;
    int abort_status;
    int abort_after_headers;
    int headers_done;
};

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

static int has_control(const char *text) {
    const unsigned char *p = (const unsigned char *)text;
    for (; p && *p; p++)
        if (*p < 0x20 || *p == 0x7f) return 1;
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

static size_t header_cb(char *buffer, size_t size, size_t nitems, void *userdata) {
    struct header_ctx *ctx = userdata;
    size_t total = size * nitems;
    if (!ctx) return total;
    if (ctx->file) fwrite(buffer, 1, total, ctx->file);
    /* Parse the HTTP status line: HTTP/x.y NNN ... (also HTTP/2 200). */
    if (total >= 8 && !strncmp(buffer, "HTTP/", 5)) {
        const char *end = buffer + total;
        const char *p = buffer + 5;
        while (p < end && *p && *p != ' ' && *p != '\r' && *p != '\n') p++;
        while (p < end && *p == ' ') p++;
        if (p + 3 <= end &&
            isdigit((unsigned char)p[0]) &&
            isdigit((unsigned char)p[1]) &&
            isdigit((unsigned char)p[2]))
            ctx->status_code = (p[0] - '0') * 100 + (p[1] - '0') * 10 + (p[2] - '0');
        return total;
    }
    /* The empty line ends the response header block (also for HTTP/2). */
    if (ctx->abort_after_headers && ctx->status_code > 0 &&
        ((total == 1 && buffer[0] == '\n') ||
         (total == 2 && buffer[0] == '\r' && buffer[1] == '\n'))) {
        ctx->headers_done = 1;
        return 0;
    }
    return total;
}

static int progress_cb(void *userdata, curl_off_t dltotal, curl_off_t dlnow,
                       curl_off_t ultotal, curl_off_t ulnow) {
    struct header_ctx *ctx = userdata;
    (void)dltotal; (void)dlnow; (void)ultotal; (void)ulnow;
    if (ctx && ctx->abort_status > 0 && ctx->status_code == ctx->abort_status)
        return 1;
    return 0;
}

static int header_name_allowed(const char *line) {
    static const char *forbidden[] = {
        "authorization", "proxy-authorization", "cookie", "set-cookie",
        "x-api-key", "api-key", "x-auth-token", "host", "content-length",
        "transfer-encoding", NULL
    };
    const char *colon = strchr(line, ':');
    char name[64];
    size_t len, i;
    int k;
    if (!colon) return 0;
    len = (size_t)(colon - line);
    if (len == 0 || len >= sizeof(name)) return 0;
    for (i = 0; i < len; i++) {
        unsigned char c = (unsigned char)line[i];
        if (!(isalnum(c) || c == '-')) return 0;
        name[i] = (char)tolower(c);
    }
    name[len] = '\0';
    for (k = 0; forbidden[k]; k++)
        if (!strcmp(name, forbidden[k])) return 0;
    if (has_control(line)) return 0;
    return 1;
}

static int auth_env_name_ok(const char *name) {
    const unsigned char *p = (const unsigned char *)name;
    if (!name || strncmp(name, "CFIP_", 5) != 0 || !name[5]) return 0;
    for (; *p; p++)
        if (!(isalnum(*p) || *p == '_')) return 0;
    return 1;
}

static const char *http_version_name(long v) {
    switch (v) {
        case CURL_HTTP_VERSION_1_0: return "1.0";
        case CURL_HTTP_VERSION_1_1: return "1.1";
        case CURL_HTTP_VERSION_2_0: return "2";
        default: return (v >= 30) ? "3" : "";
    }
}

int main(int argc, char **argv) {
    CURL *curl = NULL;
    CURLcode rc;
    FILE *sink = NULL;
    struct curl_slist *resolve = NULL, *connect_to = NULL;
    struct curl_slist *headers = NULL;
    const char *url = NULL, *cacert = NULL, *header_file = NULL;
    const char *auth_mode = NULL, *auth_user = NULL, *auth_env = NULL;
    const char *body_file = NULL, *method = NULL;
    char *body = NULL;
    long body_len = 0;
    long long body_read = 0;
    const char *mark_env = getenv("CFIP_SO_MARK");
    long connect_ms = 0, total_ms = 0;
    long ip_resolve = CURL_IPRESOLVE_WHATEVER;
    long http_version = CURL_HTTP_VERSION_NONE;
    long abort_status = 0, want_http_version = 0, no_body = 0;
    int i = 1, bad = 0, preflight_only = 0, exit_code = 125;
    struct header_ctx hctx;
    memset(&hctx, 0, sizeof(hctx));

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
        } else if (!strcmp(a, "-I")) {
            no_body = 1;
            method = "HEAD";
        } else if (!strcmp(a, "--noproxy")) {
            if (!next || strcmp(next, "*")) bad = 1; else i++;
        } else if (!strcmp(a, "--connect-timeout")) {
            if (!next || parse_seconds(next, &connect_ms)) bad = 1; else i++;
        } else if (!strcmp(a, "--max-time")) {
            if (!next || parse_seconds(next, &total_ms)) bad = 1; else i++;
        } else if (!strcmp(a, "--resolve")) {
            if (!next || has_control(next)) bad = 1;
            else { resolve = curl_slist_append(resolve, next); i++; }
        } else if (!strcmp(a, "--connect-to")) {
            if (!next || has_control(next)) bad = 1;
            else { connect_to = curl_slist_append(connect_to, next); i++; }
        } else if (!strcmp(a, "--cacert")) {
            if (!next || has_control(next)) bad = 1; else { cacert = next; i++; }
        } else if (!strcmp(a, "-D")) {
            if (!next || !*next || has_control(next)) bad = 1;
            else { header_file = next; i++; }
        } else if (!strcmp(a, "-H")) {
            if (!next || !*next || strlen(next) > 1024 || !header_name_allowed(next)) bad = 1;
            else { headers = curl_slist_append(headers, next); i++; }
        } else if (!strcmp(a, "-X")) {
            if (!next || (strcmp(next, "GET") && strcmp(next, "POST") &&
                strcmp(next, "PUT") && strcmp(next, "OPTIONS") && strcmp(next, "HEAD"))) {
                bad = 1;
            } else {
                method = next;
                if (!strcmp(next, "HEAD")) no_body = 1;
                i++;
            }
        } else if (!strcmp(a, "--http1.1")) {
            http_version = CURL_HTTP_VERSION_1_1;
        } else if (!strcmp(a, "--http2")) {
            http_version = CURL_HTTP_VERSION_2TLS;
        } else if (!strcmp(a, "--http2-prior-knowledge")) {
            http_version = CURL_HTTP_VERSION_2_PRIOR_KNOWLEDGE;
        } else if (!strcmp(a, "--data-binary")) {
            if (!next || next[0] != '@' || has_control(next)) bad = 1;
            else { body_file = next + 1; i++; }
        } else if (!strcmp(a, "--abort-after-headers")) {
            hctx.abort_after_headers = 1;
        } else if (!strcmp(a, "--abort-on-status")) {
            if (!next || !isdigit((unsigned char)next[0])) bad = 1;
            else {
                char *end = NULL;
                abort_status = strtol(next, &end, 10);
                if (!end || *end || abort_status < 100 || abort_status > 599) bad = 1;
                else i++;
            }
        } else if (!strcmp(a, "--auth-mode")) {
            if (!next || (strcmp(next, "basic") && strcmp(next, "digest"))) bad = 1;
            else { auth_mode = next; i++; }
        } else if (!strcmp(a, "--auth-user")) {
            if (!next || !*next || strlen(next) > 128 || strchr(next, ':') ||
                has_control(next)) bad = 1;
            else { auth_user = next; i++; }
        } else if (!strcmp(a, "--auth-env")) {
            if (!next || !auth_env_name_ok(next)) bad = 1;
            else { auth_env = next; i++; }
        } else if (!strcmp(a, "-o")) {
            if (!next || strcmp(next, "/dev/null")) bad = 1; else i++;
        } else if (!strcmp(a, "-w")) {
            if (!next) bad = 1;
            else if (!strcmp(next, WANT_FORMAT_GENERIC)) want_http_version = 1;
            else if (strcmp(next, WANT_FORMAT_LEGACY)) bad = 1;
            if (!bad) i++;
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
    if (!bad && url) {
        size_t ulen = strlen(url);
        if (ulen > 4096 || has_control(url) ||
            (strncmp(url, "http://", 7) && strncmp(url, "https://", 8))) bad = 1;
    }
    if (!bad && auth_mode && (!auth_user || !auth_env)) bad = 1;
    if (!bad && auth_user && !auth_mode) bad = 1;
    if (!bad && body_file && !method) method = "POST";
    if (bad || (!preflight_only && (!url || (!resolve && !connect_to) ||
        connect_ms <= 0 || total_ms <= 0)) || (preflight_only && (url || resolve || connect_to))) {
        fprintf(stderr, "usage: CFIP_SO_MARK=0x2a cfip-mark-curl [-4|-6] "
                "--resolve HOST:443:IP --connect-timeout S --max-time S "
                "--noproxy '*' -o /dev/null -w '<format>' URL\n");
        curl_slist_free_all(resolve);
        curl_slist_free_all(connect_to);
        curl_slist_free_all(headers);
        free(body);
        return 125;
    }
    if (preflight() != 0) {
        curl_slist_free_all(resolve);
        curl_slist_free_all(connect_to);
        curl_slist_free_all(headers);
        free(body);
        return 125;
    }
    if (preflight_only) {
        curl_slist_free_all(resolve);
        curl_slist_free_all(connect_to);
        curl_slist_free_all(headers);
        free(body);
        return 0;
    }

    if (body_file) {
        FILE *bf = fopen(body_file, "rb");
        if (!bf) {
            fprintf(stderr, "cfip-mark-curl: cannot open request body\n");
            curl_slist_free_all(resolve);
            curl_slist_free_all(connect_to);
            curl_slist_free_all(headers);
            return 125;
        }
        if (fseek(bf, 0, SEEK_END) == 0) body_len = ftell(bf);
        if (body_len < 0 || body_len > 65536) {
            fprintf(stderr, "cfip-mark-curl: request body is too large or unreadable\n");
            fclose(bf);
            curl_slist_free_all(resolve);
            curl_slist_free_all(connect_to);
            curl_slist_free_all(headers);
            return 125;
        }
        rewind(bf);
        body = malloc((size_t)body_len + 1);
        if (!body) {
            fclose(bf);
            curl_slist_free_all(resolve);
            curl_slist_free_all(connect_to);
            curl_slist_free_all(headers);
            return 125;
        }
        body_read = body_len > 0 ? (long long)fread(body, 1, (size_t)body_len, bf) : 0;
        fclose(bf);
        if (body_read < 0 || body_read != body_len) {
            free(body);
            curl_slist_free_all(resolve);
            curl_slist_free_all(connect_to);
            curl_slist_free_all(headers);
            return 125;
        }
    }

    if (header_file) {
        hctx.file = fopen(header_file, "w");
        if (!hctx.file) {
            fprintf(stderr, "cfip-mark-curl: cannot open header file\n");
            free(body);
            curl_slist_free_all(resolve);
            curl_slist_free_all(connect_to);
            curl_slist_free_all(headers);
            return 125;
        }
    }
    hctx.abort_status = (int)abort_status;

    curl_global_init(CURL_GLOBAL_DEFAULT);
    /* curl_easy_setopt(CURLOPT_HTTP_VERSION) silently falls back to HTTP/1.1
     * when libcurl was built without HTTP/2. The probe must be able to report
     * http2_unsupported, not treat that downgrade as a valid contract pass. */
    if (http_version == CURL_HTTP_VERSION_2TLS || http_version == CURL_HTTP_VERSION_2_PRIOR_KNOWLEDGE) {
        const curl_version_info_data *vi = curl_version_info(CURLVERSION_NOW);
        if (!vi || !(vi->features & CURL_VERSION_HTTP2)) {
            fprintf(stderr, "cfip-mark-curl: HTTP/2 support is unavailable in this libcurl build\n");
            if (hctx.file) fclose(hctx.file);
            free(body);
            curl_slist_free_all(resolve);
            curl_slist_free_all(connect_to);
            curl_slist_free_all(headers);
            curl_global_cleanup();
            return 1;
        }
    }
    curl = curl_easy_init();
    if (!curl) {
        if (hctx.file) fclose(hctx.file);
        free(body);
        curl_slist_free_all(resolve);
        curl_slist_free_all(connect_to);
        curl_slist_free_all(headers);
        curl_global_cleanup();
        return 125;
    }
    curl_easy_setopt(curl, CURLOPT_URL, url);
    if (resolve) curl_easy_setopt(curl, CURLOPT_RESOLVE, resolve);
    if (connect_to) curl_easy_setopt(curl, CURLOPT_CONNECT_TO, connect_to);
    if (headers) curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_NOPROXY, "*");
    curl_easy_setopt(curl, CURLOPT_IPRESOLVE, ip_resolve);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT_MS, connect_ms);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, total_ms);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, fwrite);
    sink = fopen("/dev/null", "w");
    if (!sink) {
        rc = CURLE_WRITE_ERROR;
        goto out;
    }
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, sink);
    if (header_file || abort_status > 0 || hctx.abort_after_headers) {
        curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, header_cb);
        curl_easy_setopt(curl, CURLOPT_HEADERDATA, &hctx);
    }
    if (abort_status > 0) {
        curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, progress_cb);
        curl_easy_setopt(curl, CURLOPT_XFERINFODATA, &hctx);
    }
    if (http_version != CURL_HTTP_VERSION_NONE)
        curl_easy_setopt(curl, CURLOPT_HTTP_VERSION, http_version);
    if (no_body) curl_easy_setopt(curl, CURLOPT_NOBODY, 1L);
    if (method && strcmp(method, "HEAD"))
        curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method);
    if (body) {
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, body_len);
    }
    if (auth_mode) {
        const char *password = getenv(auth_env);
        if (!password) {
            fprintf(stderr, "cfip-mark-curl: credential environment is missing\n");
            if (curl) curl_easy_cleanup(curl);
            if (sink) fclose(sink);
            if (hctx.file) fclose(hctx.file);
            curl_global_cleanup();
            free(body);
            curl_slist_free_all(resolve);
            curl_slist_free_all(connect_to);
            curl_slist_free_all(headers);
            return 125;
        }
        curl_easy_setopt(curl, CURLOPT_USERNAME, auth_user);
        curl_easy_setopt(curl, CURLOPT_PASSWORD, password);
        curl_easy_setopt(curl, CURLOPT_HTTPAUTH,
            !strcmp(auth_mode, "digest") ? CURLAUTH_DIGEST : CURLAUTH_BASIC);
    }
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, 1L);
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, 2L);
    if (cacert) curl_easy_setopt(curl, CURLOPT_CAINFO, cacert);
    curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 0L);
    curl_easy_setopt(curl, CURLOPT_SOCKOPTFUNCTION, sockopt_cb);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);

    rc = curl_easy_perform(curl);
    {
        long code = 0, httpver = 0;
        double connect = 0, appconnect = 0, starttransfer = 0, total = 0;
        char *remote = "";
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &code);
        curl_easy_getinfo(curl, CURLINFO_CONNECT_TIME, &connect);
        curl_easy_getinfo(curl, CURLINFO_APPCONNECT_TIME, &appconnect);
        curl_easy_getinfo(curl, CURLINFO_STARTTRANSFER_TIME, &starttransfer);
        curl_easy_getinfo(curl, CURLINFO_TOTAL_TIME, &total);
        curl_easy_getinfo(curl, CURLINFO_PRIMARY_IP, &remote);
        curl_easy_getinfo(curl, CURLINFO_HTTP_VERSION, &httpver);
        if (want_http_version)
            printf("%ld,%.6f,%.6f,%.6f,%.6f,%s,%s", code, connect, appconnect,
                   starttransfer, total, remote ? remote : "", http_version_name(httpver));
        else
            printf("%ld,%.6f,%.6f,%.6f,%.6f,%s", code, connect, appconnect,
                   starttransfer, total, remote ? remote : "");
    }
    if (hctx.headers_done && hctx.abort_after_headers && rc == CURLE_WRITE_ERROR) {
        /* Controlled abort once the response header block is complete. */
        exit_code = 42;
    } else if (rc != CURLE_OK) {
        fprintf(stderr, "cfip-mark-curl: curl: %s\n", curl_easy_strerror(rc));
        exit_code = (int)rc;
    } else {
        exit_code = 0;
    }

out:
    if (curl) curl_easy_cleanup(curl);
    if (sink) fclose(sink);
    if (hctx.file) fclose(hctx.file);
    curl_slist_free_all(resolve);
    curl_slist_free_all(connect_to);
    curl_slist_free_all(headers);
    free(body);
    curl_global_cleanup();
    return exit_code;
}