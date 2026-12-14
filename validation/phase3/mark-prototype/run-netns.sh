#!/usr/bin/env bash
# Isolated CFI SO_MARK experiment. Run on the Ubuntu validation host as a user
# with passwordless sudo. All writes are under ROOT; only uniquely named netns
# and veth devices created by this script are removed. No host nft/ip rule is
# changed. The product tree is not used or modified.
set -euo pipefail
ROOT="${CFIP_MARK_ROOT:-/mnt/storage/cfi-phase3-mark}"
OUT="${CFIP_MARK_OUT:-$ROOT/evidence/run-$(date +%Y%m%d-%H%M%S)}"
HERE="$(cd "$(dirname "$0")" && pwd)"
NS="cfim$$"
ENS="cfie$$"
CIF="cfic$$"
EIF="cfie$$"
MARK=42
WRONG=43
mkdir -p "$OUT"
chmod 755 "$OUT"
exec > >(tee "$OUT/orchestrator.log") 2>&1
echo "ROOT=$ROOT OUT=$OUT NS=$NS ENS=$ENS"
date -Is
uname -a
"$ROOT/toolchain/go/bin/go" version
curl --version | head -1
nft --version
tcpdump --version 2>&1 | head -1

SERVICE_PIDS=()
cleanup() {
    set +e
    local ns pid
    for ns in "$NS" "$ENS"; do
        for pid in $(sudo -n ip netns pids "$ns" 2>/dev/null); do sudo -n kill -TERM "$pid" 2>/dev/null; done
    done
    sleep 0.3
    for ns in "$NS" "$ENS"; do
        for pid in $(sudo -n ip netns pids "$ns" 2>/dev/null); do sudo -n kill -KILL "$pid" 2>/dev/null; done
    done
    for pid in "${SERVICE_PIDS[@]}"; do sudo -n kill -KILL "$pid" 2>/dev/null; done
    sudo -n ip netns del "$NS" 2>/dev/null
    sudo -n ip netns del "$ENS" 2>/dev/null
    sudo -n ip link del "$CIF" 2>/dev/null
    sudo -n ip link del "$EIF" 2>/dev/null
}
trap cleanup EXIT

openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 1 \
    -keyout "$OUT/key.pem" -out "$OUT/cert.pem" \
    -subj "/CN=probe.cfip.test" \
    -addext "subjectAltName=DNS:probe.cfip.test" >/dev/null 2>&1
chmod 644 "$OUT/cert.pem" "$OUT/key.pem"
cat "$OUT/cert.pem" >"$OUT/test-ca-bundle.pem"

sudo -n ip netns add "$NS"
sudo -n ip netns add "$ENS"
sudo -n ip link add "$CIF" type veth peer name "$EIF"
sudo -n ip link set "$CIF" netns "$NS"
sudo -n ip link set "$EIF" netns "$ENS"
sudo -n ip netns exec "$NS" ip link set lo up
sudo -n ip netns exec "$NS" ip link set "$CIF" name eth0
sudo -n ip netns exec "$NS" ip addr add 10.77.0.1/24 dev eth0
sudo -n ip netns exec "$NS" ip addr add fd77::1/64 dev eth0 nodad
sudo -n ip netns exec "$NS" ip link set eth0 up
sudo -n ip netns exec "$ENS" ip link set lo up
sudo -n ip netns exec "$ENS" ip link set "$EIF" name eth0
sudo -n ip netns exec "$ENS" ip addr add 10.77.0.2/24 dev eth0
sudo -n ip netns exec "$ENS" ip addr add fd77::2/64 dev eth0 nodad
sudo -n ip netns exec "$ENS" ip link set eth0 up

sudo -n ip netns exec "$NS" ip rule add fwmark "$MARK/0xff" lookup 100
sudo -n ip netns exec "$NS" ip route add 10.77.0.0/24 dev eth0 table 100
sudo -n ip netns exec "$NS" ip -6 rule add fwmark "$MARK/0xff" lookup 100
sudo -n ip netns exec "$NS" ip -6 route add fd77::/64 dev eth0 table 100
sudo -n ip netns exec "$NS" nft -f - <<'NFT'
table inet cfi_mark_test {
    chain output {
        type nat hook output priority dstnat; policy accept;
        meta mark & 0xff == 0x2a counter return comment "mark_exempt"
        ip daddr 10.77.0.2 tcp dport 443 counter redirect to :7892 comment "proxy_v4"
        ip6 daddr fd77::2 tcp dport 443 counter redirect to :7892 comment "proxy_v6"
    }
}
NFT

sudo -n ip netns exec "$ENS" python3 "$HERE/cfip-tls-endpoint.py" \
    --service direct --bind 10.77.0.2 --port 443 --cert "$OUT/cert.pem" --key "$OUT/key.pem" \
    --log "$OUT/direct.events.ndjson" --ready "$OUT/direct-v4.ready" &
DP4=$!; SERVICE_PIDS+=("$DP4")
sudo -n ip netns exec "$ENS" python3 "$HERE/cfip-tls-endpoint.py" \
    --service direct6 --bind fd77::2 --port 443 --cert "$OUT/cert.pem" --key "$OUT/key.pem" \
    --log "$OUT/direct6.events.ndjson" --ready "$OUT/direct-v6.ready" &
DP6=$!; SERVICE_PIDS+=("$DP6")
sudo -n ip netns exec "$NS" python3 "$HERE/cfip-tls-endpoint.py" \
    --service proxy --bind 127.0.0.1 --port 7892 --cert "$OUT/cert.pem" --key "$OUT/key.pem" \
    --log "$OUT/proxy.events.ndjson" --ready "$OUT/proxy-v4.ready" &
PP4=$!; SERVICE_PIDS+=("$PP4")
sudo -n ip netns exec "$NS" python3 "$HERE/cfip-tls-endpoint.py" \
    --service proxy6 --bind ::1 --port 7892 --cert "$OUT/cert.pem" --key "$OUT/key.pem" \
    --log "$OUT/proxy6.events.ndjson" --ready "$OUT/proxy-v6.ready" &
PP6=$!; SERVICE_PIDS+=("$PP6")
for f in direct-v4 direct-v6 proxy-v4 proxy-v6; do
    for _ in $(seq 1 100); do [ -s "$OUT/$f.ready" ] && break; sleep 0.05; done
    test -s "$OUT/$f.ready" || { echo "endpoint not ready: $f"; exit 1; }
done
echo endpoints-ready

cat >"$OUT/topology.txt" <<EOF
mark=$MARK mask=0xff wrong=$WRONG
direct_v4=10.77.0.2:443 direct_v6=[fd77::2]:443 proxy=127.0.0.1:7892,[::1]:7892
client_ns=$NS edge_ns=$ENS
EOF
{
    echo '=== ip rule v4 ==='; sudo -n ip netns exec "$NS" ip rule show
    echo '=== table 100 v4 ==='; sudo -n ip netns exec "$NS" ip route show table 100
    echo '=== route plain v4 ==='; sudo -n ip netns exec "$NS" ip route get 10.77.0.2
    echo '=== route mark v4 ==='; sudo -n ip netns exec "$NS" ip route get 10.77.0.2 mark "$MARK"
    echo '=== ip rule v6 ==='; sudo -n ip netns exec "$NS" ip -6 rule show
    echo '=== table 100 v6 ==='; sudo -n ip netns exec "$NS" ip -6 route show table 100
    echo '=== route plain v6 ==='; sudo -n ip netns exec "$NS" ip -6 route get fd77::2
    echo '=== route mark v6 ==='; sudo -n ip netns exec "$NS" ip -6 route get fd77::2 mark "$MARK"
    echo '=== nft ==='; sudo -n ip netns exec "$NS" nft -a list ruleset
} >"$OUT/routing-and-nft.txt" 2>&1

printf '10.77.0.2/32\n' >"$OUT/input4.txt"
printf 'fd77::2/128\n' >"$OUT/input6.txt"
for i in $(seq 1 8); do printf '10.77.0.2/32\n'; done >"$OUT/input8.txt"

# case label expected-endpoint expected-rc family stage
begin_case() {
    LABEL=$1
    local expected=$2
    CAPTURE_IF=eth0
    [ "$expected" = proxy ] && CAPTURE_IF=lo
    CASE="$OUT/cases/$LABEL"
    mkdir -p "$CASE"
    : >"$OUT/proxy.events.ndjson"; : >"$OUT/proxy6.events.ndjson"
    : >"$OUT/direct.events.ndjson"; : >"$OUT/direct6.events.ndjson"
    sudo -n ip netns exec "$NS" nft -j list ruleset >"$CASE/nft-before.json"
    : >"$CASE/eth0.pcap"; : >"$CASE/lo.pcap"
    TCP1=""; TCP2=""
    if [ "$expected" != none ]; then
        sudo -n ip netns exec "$NS" timeout 4 tcpdump -Z root -i "$CAPTURE_IF" \
            -s 160 -U -c 8 -w "$CASE/$CAPTURE_IF.pcap" >/dev/null 2>"$CASE/tcpdump-$CAPTURE_IF.err" &
        TCP1=$!
        for _ in $(seq 1 50); do
            grep -q "listening on $CAPTURE_IF" "$CASE/tcpdump-$CAPTURE_IF.err" 2>/dev/null && break
            sleep 0.05
        done
        grep -q "listening on $CAPTURE_IF" "$CASE/tcpdump-$CAPTURE_IF.err" || {
            echo "tcpdump did not become ready for $LABEL"; exit 1;
        }
    fi
}
end_case() {
    set +e
    # Let AF_PACKET drain packets counted by the kernel before SIGINT.
    sleep 0.5
    [ -n "$TCP1" ] && sudo -n ip netns exec "$NS" pkill -INT -x tcpdump 2>/dev/null || true
    wait "$TCP1" "$TCP2" 2>/dev/null
    set -e
    sudo -n ip netns exec "$NS" nft -j list ruleset >"$CASE/nft-after.json"
    for f in proxy proxy6 direct direct6; do
        cp "$OUT/$f.events.ndjson" "$CASE/$f.events.ndjson"
    done
    sudo -n tcpdump -n -nn -r "$CASE/eth0.pcap" >"$CASE/eth0.txt" 2>&1 || true
    sudo -n tcpdump -n -nn -r "$CASE/lo.pcap" >"$CASE/lo.txt" 2>&1 || true
    sudo -n chmod -R a+rX "$CASE" 2>/dev/null || true
    echo "$LABEL rc=$ACTUAL_RC"
}

selected() {
    [ -z "${CFIP_ONLY:-}" ] && return 0
    case ",$CFIP_ONLY," in *",$1,"*) return 0 ;; *) return 1 ;; esac
}

run_cfst() {
    local label=$1 expected=$2 wantrc=$3 mark=$4 asnobody=$5 family=$6 stage=$7
    local input url ipver extra=() rc
    selected "$label" || return 0
    begin_case "$label" "$expected"
    case "$family" in 4) input="$OUT/input4.txt"; ipver=4;; 6) input="$OUT/input6.txt"; ipver=6;; esac
    url="https://probe.cfip.test/"
    case "$stage" in
        tcp) extra=(-dd);;
        http) extra=(-httping -httping-code 200 -url "$url" -dd);;
        download) extra=(-url "https://probe.cfip.test/fast" -dn 1 -dt 1);;
        download-slow) extra=(-url "https://probe.cfip.test/slow" -dn 1 -dt 1);;
        concurrent) input="$OUT/input8.txt"; extra=(-dd -n 8 -t 2);;
        *) echo "bad stage $stage"; exit 99;;
    esac
    [ "$stage" = concurrent ] || extra=(-n 1 -t 1 "${extra[@]}")
    local cmd=("$ROOT/bin/cfst-mark" -f "$input" "${extra[@]}" -p 1 -o "$CASE/result.csv" -so-mark "$mark")
    echo "${cmd[*]}" >"$CASE/command.txt"
    echo "$expected $wantrc $family $stage cfst mark=$mark nobody=$asnobody" >"$CASE/expect.txt"
    set +e
    if [ "$asnobody" = yes ]; then
        sudo -n ip netns exec "$NS" setpriv --reuid=65534 --regid=65534 --clear-groups \
            env SSL_CERT_FILE="$OUT/test-ca-bundle.pem" timeout 20 /usr/bin/time -v "${cmd[@]}" >"$CASE/stdout-stderr.txt" 2>&1
    else
        sudo -n ip netns exec "$NS" env SSL_CERT_FILE="$OUT/test-ca-bundle.pem" \
            timeout 20 /usr/bin/time -v "${cmd[@]}" >"$CASE/stdout-stderr.txt" 2>&1
    fi
    rc=$?
    set -e
    ACTUAL_RC=$rc
    printf '%s\n' "$rc" >"$CASE/rc.txt"
    end_case
}

run_curl() {
    local label=$1 expected=$2 wantrc=$3 mark=$4 asnobody=$5 family=$6 path=$7
    local resolve url cmd rc
    selected "$label" || return 0
    begin_case "$label" "$expected"
    if [ "$family" = 6 ]; then
        resolve="probe.cfip.test:443:[fd77::2]"
        url="https://probe.cfip.test$path"
        cmd=("$ROOT/bin/cfip-mark-curl" -6)
    else
        resolve="probe.cfip.test:443:10.77.0.2"
        url="https://probe.cfip.test$path"
        cmd=("$ROOT/bin/cfip-mark-curl" -4)
    fi
    cmd+=(--noproxy '*' --connect-timeout 2 --max-time 2 --resolve "$resolve" \
          --cacert "$OUT/cert.pem" -o /dev/null \
          -w '%{http_code},%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total},%{remote_ip}' "$url")
    echo "CFIP_SO_MARK=$mark ${cmd[*]}" >"$CASE/command.txt"
    echo "$expected $wantrc $family https mark=$mark nobody=$asnobody" >"$CASE/expect.txt"
    set +e
    if [ "$asnobody" = yes ]; then
        sudo -n ip netns exec "$NS" env CFIP_SO_MARK="$mark" setpriv --reuid=65534 --regid=65534 --clear-groups \
            timeout 10 /usr/bin/time -v "${cmd[@]}" >"$CASE/stdout-stderr.txt" 2>&1
    else
        sudo -n ip netns exec "$NS" env CFIP_SO_MARK="$mark" \
            timeout 10 /usr/bin/time -v "${cmd[@]}" >"$CASE/stdout-stderr.txt" 2>&1
    fi
    rc=$?
    set -e
    ACTUAL_RC=$rc
    printf '%s\n' "$rc" >"$CASE/rc.txt"
    end_case
}

# CFST TCPing: plain/wrong marks hit the transparent proxy; correct mark and
# preflight failure never rely on GID/UID firewall exemptions.
run_cfst cfst-tcp-plain proxy 0 0 no 4 tcp
run_cfst cfst-tcp-mark direct 0 "$MARK" no 4 tcp
run_cfst cfst-tcp-wrong proxy 0 "$WRONG" no 4 tcp
run_cfst cfst-tcp-denied none 125 "$MARK" yes 4 tcp
run_cfst cfst-http-plain proxy 0 0 no 4 http
run_cfst cfst-http-mark direct 0 "$MARK" no 4 http
run_cfst cfst-http-wrong proxy 0 "$WRONG" no 4 http
run_cfst cfst-http-denied none 125 "$MARK" yes 4 http
run_cfst cfst-download-plain proxy 0 0 no 4 download
run_cfst cfst-download-mark direct 0 "$MARK" no 4 download
run_cfst cfst-download-wrong proxy 0 "$WRONG" no 4 download
run_cfst cfst-download-denied none 125 "$MARK" yes 4 download

run_curl curl-https-plain proxy 0 0 no 4 /
run_curl curl-https-mark direct 0 "$MARK" no 4 /
run_curl curl-https-wrong proxy 0 "$WRONG" no 4 /
run_curl curl-https-denied none 125 "$MARK" yes 4 /
run_curl curl-https-timeout direct 28 "$MARK" no 4 /slow
run_cfst cfst-concurrent-mark direct 0 "$MARK" no 4 concurrent
run_cfst cfst-download-slow direct 0 "$MARK" no 4 download-slow

run_cfst cfst-v6-tcp-mark direct 0 "$MARK" no 6 tcp
run_cfst cfst-v6-http-mark direct 0 "$MARK" no 6 http
run_cfst cfst-v6-download-mark direct 0 "$MARK" no 6 download
run_curl curl-v6-plain proxy 0 0 no 6 /
run_curl curl-v6-mark direct 0 "$MARK" no 6 /

# Stop endpoints before collecting final global ruleset.
kill "$DP4" "$DP6" "$PP4" "$PP6" 2>/dev/null || true
wait "$DP4" "$DP6" "$PP4" "$PP6" 2>/dev/null || true
sudo -n ip netns exec "$NS" nft -j list ruleset >"$OUT/nft-final.json"
sudo -n ip netns exec "$NS" nft list ruleset >"$OUT/nft-final.txt"
python3 "$HERE/verify-cases.py" "$OUT"
echo "EVIDENCE=$OUT"
