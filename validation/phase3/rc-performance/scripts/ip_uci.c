/* Read-only deterministic ip/uci fixtures for CFI performance measurements. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int fixture_budget(void) {
    const char *s = getenv("CFIP_PERF_BUDGET");
    int n = s ? atoi(s) : 128;
    return n == 512 ? 512 : 128;
}

static int is_get(const char *s) { return s && strcmp(s, "get") == 0; }

static int ip_main(int argc, char **argv) {
    int family4 = 0, family6 = 0, i = 1;
    if (i < argc && strcmp(argv[i], "-4") == 0) { family4 = 1; i++; }
    if (i < argc && strcmp(argv[i], "-6") == 0) { family6 = 1; i++; }
    (void)family4;
    if (i + 1 < argc && strcmp(argv[i], "rule") == 0 && strcmp(argv[i+1], "show") == 0) {
        puts("0: from all lookup local");
        puts("32766: from all lookup main");
        return 0;
    }
    if (i + 1 < argc && strcmp(argv[i], "route") == 0 && is_get(argv[i+1])) {
        if (i + 2 >= argc) return 2;
        if (family6)
            printf("%s via fe80::1 dev eth0 src 2001:db8::2\n", argv[i+2]);
        else
            printf("%s via 192.0.2.1 dev eth0 src 198.18.0.1\n", argv[i+2]);
        return 0;
    }
    if (family6 && i + 2 < argc && strcmp(argv[i], "-o") == 0 && strcmp(argv[i+1], "addr") == 0) {
        puts("6: eth0 inet6 2001:db8::2/64 scope global");
        return 0;
    }
    return 0;
}

static void uci_value(const char *key) {
    int budget = fixture_budget();
    if (!key) return;
    if (strcmp(key, "cf_ip.main.enabled") == 0) puts("1");
    else if (strcmp(key, "cf_ip.main.bypass_proxy") == 0) puts("1");
    else if (strcmp(key, "cf_ip.main.ip_type") == 0) puts("ipv4");
    else if (strcmp(key, "cf_ip.main.candidate_budget") == 0) printf("%d\n", budget);
    else if (strcmp(key, "cf_ip.main.work_dir") == 0) puts("/usr/bin");
    else if (strcmp(key, "cf_ip.main.validation_domains") == 0) puts("perf.invalid");
    else if (strcmp(key, "cf_ip.main.cron_interval") == 0) puts("6h");
    else if (strcmp(key, "cf_ip.main.cron_custom") == 0) puts("");
    else if (strstr(key, ".enabled") || strstr(key, ".mode")) {
        if (strcmp(key, "cf_ip.rill.mode") == 0) puts("off");
        else puts("0");
    }
}

static void uci_show(void) {
    int budget = fixture_budget();
    puts("cf_ip.main=settings");
    puts("cf_ip.main.enabled='1'");
    puts("cf_ip.main.bypass_proxy='1'");
    puts("cf_ip.main.ip_type='ipv4'");
    printf("cf_ip.main.candidate_budget='%d'\n", budget);
    puts("cf_ip.main.ip_count='4'");
    puts("cf_ip.main.probe_top_count='8'");
    puts("cf_ip.main.max_probe_count='8'");
    puts("cf_ip.main.validation_domains='perf.invalid'");
    puts("cf_ip.main.work_dir='/usr/bin'");
    puts("cf_ip.main.cron_interval='6h'");
    puts("cf_ip.main.reuse_enabled='0'");
    puts("cf_ip.hosts=hosts");
    puts("cf_ip.hosts.enabled='0'");
    puts("cf_ip.lan=lan");
    puts("cf_ip.lan.enabled='0'");
    puts("cf_ip.rill=rill");
    puts("cf_ip.rill.enabled='0'");
    puts("cf_ip.rill.mode='off'");
}

static int uci_main(int argc, char **argv) {
    int i;
    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-q") == 0) continue;
        if (strcmp(argv[i], "show") == 0) { uci_show(); return 0; }
        if (strcmp(argv[i], "get") == 0 && i + 1 < argc) { uci_value(argv[i+1]); return 0; }
        if (strcmp(argv[i], "changes") == 0) return 0;
        if (strcmp(argv[i], "set") == 0 || strcmp(argv[i], "commit") == 0 ||
            strcmp(argv[i], "revert") == 0 || strcmp(argv[i], "delete") == 0) {
            fprintf(stderr, "read-only uci fixture rejects writes\n");
            return 99;
        }
    }
    return 0;
}

int main(int argc, char **argv) {
    const char *base = strrchr(argv[0], '/');
    base = base ? base + 1 : argv[0];
    if (strcmp(base, "uci") == 0) return uci_main(argc, argv);
    return ip_main(argc, argv);
}
