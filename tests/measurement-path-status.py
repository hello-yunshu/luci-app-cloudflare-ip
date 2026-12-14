#!/usr/bin/env python3
"""Current measurement conditions must never be satisfied by last-run evidence.

Runs the real `cmd_status` entry point with a controlled environment:

* the persisted status record and the persisted `measurement-path.json` both
  claim a proven direct path (historical success);
* the live, read-only resolve cannot read the firewall inventory, so the
  current condition is unproven;
* the result must report an unproven `measurementPath`, keep the historical
  record only under `measurementPathLastRun`, and never copy historical
  `proven=true` into the current object.

A second case feeds a readable, interception-free ruleset and expects the
current object to become proven while the historical record stays separate.

Also asserts the authoritative commit contract is present in the run entry
points: a bypass-on run and Reuse validation must require `proven=true`, not
merely "not unsupported".
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / 'package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2'
REUSE = ROOT / 'package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/reuse.sh'
BASH = shutil.which('bash')

SOURCE = CLI.read_text()
REUSE_SOURCE = REUSE.read_text()
failures = []


def check(condition, message):
    if not condition:
        failures.append(message)


# --- Static commit contract ------------------------------------------------
check('CFIP_DP_PROVEN:-false}" != true' in SOURCE,
      'run_v2 does not require proven=true for bypass-on authoritative capture')
check('"$CFIP_MEASUREMENT_PATH_MODE" == unsupported ]] ||' in SOURCE,
      'run_v2 authoritative gate no longer checks the resolved mode')
check('cfip_dp_capture authoritative' in REUSE_SOURCE,
      'Reuse does not re-resolve an authoritative candidate scope')
check('CFIP_DP_PROVEN:-false}" != true' in REUSE_SOURCE,
      'Reuse does not require proven=true before validating')
check('CFIP_DP_MODE=native; CFIP_DP_REASON=firewall_inventory_unavailable; CFIP_DP_PROVEN=false' in SOURCE
      or "CFIP_DP_MODE=native; CFIP_DP_REASON=firewall_inventory_unavailable; CFIP_DP_PROVEN=false" in
      (ROOT / 'package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh').read_text(),
      'unreadable firewall inventory can be reported as proven')

NATIVE_JSON = json.dumps({
    "nftables": [
        {"metainfo": {"version": "1.1.3", "release_name": "fixture", "json_schema_version": 1}},
        {"table": {"family": "inet", "name": "fw4", "handle": 1}},
        {"chain": {"family": "inet", "table": "fw4", "name": "output", "handle": 1,
                   "type": "nat", "hook": "output", "prio": -100, "policy": "accept"}}
    ]
})

with tempfile.TemporaryDirectory(prefix='cfip-path-status-') as directory:
    base = Path(directory)
    results = []

    def run_case(name, nft_mode):
        root = base / name
        status = root / 'status'
        runtime = root / 'runtime'
        init = root / 'init'
        tools = root / 'bin'
        for path in (status, runtime, init, tools):
            path.mkdir(parents=True)
        # Historical success: persisted run record and status cache agree.
        (runtime / 'measurement-path.json').write_text(json.dumps({
            'schemaVersion': 1, 'mode': 'identity', 'reason': 'identity_exempt',
            'proven': True, 'detectedMechanism': 'identity',
            'identity': {'uid': 0, 'gid': 65534}, 'families': {'ip4': {'state': 'direct'}},
            'fingerprint': 'historical', 'ipType': 'ipv4', 'bypassEnabled': True,
            'checkedAt': 100
        }))
        (status / 'status.json').write_text(json.dumps({
            'schemaVersion': 2, 'last_result': 'success', 'best_ips': ['1.1.1.1'],
            'measurementScope': ['1.1.1.1'], 'selected_ip_count': 1,
            'directPath': {'mode': 'identity', 'proven': True, 'reason': 'identity_exempt',
                           'checkedAt': 100, 'families': {'ip4': {'state': 'direct'}}}
        }))
        (tools / 'uci').write_text(
            '#!/bin/sh\n'
            'case "$*" in\n'
            '  *"show cf_ip.main"*) exit 0 ;;\n'
            '  *"get cf_ip.main.enabled"*) echo 0 ;;\n'
            '  *"get cf_ip.main.bypass_proxy"*) echo 1 ;;\n'
            '  *"get cf_ip.main.ip_type"*) echo ipv4 ;;\n'
            '  *"get cf_ip.hosts.enabled"*) echo 0 ;;\n'
            '  *) echo "" ;;\n'
            'esac\n')
        (tools / 'uci').chmod(0o755)
        if nft_mode == 'native':
            quoted = NATIVE_JSON.replace("'", "'\\''")
            nft_body = ('#!/bin/sh\ncase "$*" in\n'
                        '  "-j list ruleset") printf %s \'' + quoted + '\' ;;\n'
                        '  *) exit 1 ;;\nesac\n')
        else:
            nft_body = '#!/bin/sh\nexit 1\n'
        (tools / 'nft').write_text(nft_body)
        (tools / 'nft').chmod(0o755)
        (tools / 'ip').write_text(
            '#!/bin/sh\n'
            'case "$*" in\n'
            '  *"route get"*) echo "1.1.1.1 via 10.0.0.1 dev eth0 src 10.0.0.2" ;;\n'
            '  *) exit 0 ;;\n'
            'esac\n')
        (tools / 'ip').chmod(0o755)
        # This fixture models an nftables-only OpenWrt host. Do not inherit a
        # developer workstation's iptables-legacy-save: permission/read failure
        # there is intentionally fail-closed and has its own legacy tests.
        for legacy_tool in ('iptables-save', 'ip6tables-save',
                            'iptables-legacy-save', 'ip6tables-legacy-save'):
            (tools / legacy_tool).write_text('#!/bin/sh\nexit 127\n')
            (tools / legacy_tool).chmod(0o755)
        worker = root / 'worker.sh'
        worker.write_text(
            'source "$CFIP_TEST_CLI"\n'
            'SCRIPT_VERSION=fixture-current\n'
            'PACKAGE_RELEASE=fixture-release\n'
            'CFIP_WORK_DIR="$CFIP_TEST_WORK"\n'
            'cmd_status\n')
        env = dict(os.environ)
        env.update({
            'PATH': str(tools) + ':' + os.environ.get('PATH', ''),
            'CFIP_TEST_CLI': str(CLI),
            'CFIP_TEST_WORK': str(root / 'work'),
            'CFIP_LIB_DIR': str(ROOT / 'package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip'),
            'CFIP_STATUS_DIR': str(status),
            'CFIP_RUNTIME_DIR': str(runtime),
            'CFIP_INIT_DIR': str(init),
            'CFIP_LOG_FILE': str(root / 'log'),
        })
        run = subprocess.run([BASH, str(worker)], env=env, capture_output=True,
                             text=True, timeout=20)
        try:
            assert run.returncode == 0, run.stderr
            data = json.loads(run.stdout)
            current = data.get('measurementPathCurrent')
            last = data.get('measurementPathLastRun')
            primary = data.get('measurementPath')
            assert isinstance(current, dict), 'measurementPathCurrent missing'
            assert isinstance(last, dict) and last.get('proven') is True, \
                'last-run evidence is missing or not marked historical'
            if nft_mode == 'native':
                assert current.get('proven') is True, 'readable direct ruleset was not proven'
                assert primary.get('proven') is True, 'primary path did not follow the current condition'
            else:
                assert current.get('proven') is not True, \
                    'unreadable inventory was reported as a proven current path'
                assert current.get('reason') in ('firewall_inventory_unavailable', 'rule_inventory_unreadable'), \
                    'unexpected current reason: %r' % current.get('reason')
                assert primary.get('proven') is not True, \
                    'historical proven=true covered the current failure: %r' % primary
            results.append({'case': name, 'status': 'PASS'})
        except (AssertionError, ValueError) as error:
            failures.append('%s: %s' % (name, error))
            results.append({'case': name, 'status': 'FAIL', 'error': str(error),
                            'stdout': run.stdout[-1500:], 'stderr': run.stderr[-800:]})

    run_case('unreadable-inventory', 'fail')
    run_case('readable-direct', 'native')

print(json.dumps({'status': 'FAIL' if failures else 'PASS',
                  'scope': 'actual cmd_status current-vs-last-run separation and commit contract',
                  'results': results, 'failures': failures}, indent=2))
raise SystemExit(bool(failures))
