#!/usr/bin/env python3
"""Status reading stays cheap; only an explicit check resolves the network.

Runs the real entry points with a controlled environment:

* `cmd_status` must be a stored-evidence read. It may not run an nftables
  snapshot, one `ip route get` per candidate, or contact a software source. The
  current object is labelled `evidence:"stored"`, historical success stays under
  `measurementPathLastRun`, and no historical `proven=true` is copied into the
  current object.
* The authoritative resolver is exercised separately and must still prove a
  readable interception-free ruleset for a complete scope, while an unreadable
  inventory stays unproven.

Also asserts the authoritative commit contract is present in the run entry
points: a bypass-on run and Reuse validation must require `proven=true`, not
merely "not unsupported".
"""
import ipaddress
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
REPORT = '\n'.join(p.read_text() for p in sorted((ROOT / 'package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip').glob('cfip-*.uc')))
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
# A plain status read must not call the resolver any more.
check('CFIP_DP_NO_WRITE=1 cfip_dp_resolve' not in SOURCE.split('cmd_path_check(){', 1)[0],
      'cmd_status still runs a full resolver')
check('cfip_dp_load_evidence' in SOURCE or 'dp_load_evidence(c, status_dir, now)' in REPORT,
      'cmd_status does not rebuild the path view from stored evidence')
check('cfip_scope_select' in SOURCE or 'scope_select(status_file, mark_file' in REPORT,
      'cmd_status does not use the shared diagnostic-scope selector')
# Terminal install-task polling must stay lightweight as well: it reads the
# stored diagnostic through the shared selector instead of resolving the live
# ruleset/routes for every poll.
MARK_INSTALL = (ROOT / 'package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh').read_text()
check('local CFIP_DP_NO_WRITE=1' in SOURCE.split('cmd_path_check(){', 1)[1].split('\n}', 1)[0],
      'manual path checks must not publish last-run state')
check(all('CFIP_DP_NO_WRITE=1' in line for line in MARK_INSTALL.splitlines() if 'cfip_dp_resolve >' in line),
      'Mark verification must not overwrite measurement evidence')
TASK_STATUS = MARK_INSTALL.split('cfip_mark_task_status() {', 1)[1].split('\ncfip_mark_cancel() {', 1)[0]
check('cfip_mark_context stored' in TASK_STATUS,
      'mark-task-status terminal polling does not use the stored readback')
check('cfip_dp_resolve' not in TASK_STATUS,
      'mark-task-status terminal polling still runs the authoritative resolver')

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

    def build_fixture(name, nft_mode, complete_scope=False):
        scope_ips = [str(ip) for ip in list(ipaddress.ip_network('104.16.0.0/12').hosts())[:512]] if complete_scope else ['1.1.1.1']
        root = base / name
        status = root / 'status'
        runtime = root / 'runtime'
        init = root / 'init'
        tools = root / 'bin'
        for path in (status, runtime, init, tools):
            path.mkdir(parents=True)
        # A later diagnostic must not overwrite the completed run timestamp.
        (runtime / 'measurement-path.json').write_text(json.dumps({
            'schemaVersion': 1, 'mode': 'identity', 'reason': 'identity_exempt',
            'proven': True, 'detectedMechanism': 'identity',
            'identity': {'uid': 0, 'gid': 65534}, 'families': {'ip4': {'state': 'direct'}},
            'fingerprint': 'historical', 'ipType': 'ipv4', 'bypassEnabled': True,
            'checkedAt': 200
        }))
        cached = {
            'schemaVersion': 2, 'last_result': 'success', 'best_ips': ['1.1.1.1'],
            'measurementScope': scope_ips, 'selected_ip_count': 1,
            'directPath': {'mode': 'identity', 'proven': True, 'reason': 'identity_exempt',
                           'checkedAt': 100, 'families': {'ip4': {'state': 'direct'}}}
        }
        if complete_scope:
            cached.update({
                'ip_type': 'ipv4', 'candidate_budget': 512,
                'measurement_input_count': 512,
                'measurementScopeTotal': 512, 'measurementScopeCheckedCount': 512,
                'measurementScopeComplete': True, 'measurementScopePoolComplete': True,
                'candidateScope': {
                    'schemaVersion': 1, 'source': 'run_pool', 'rawCount': 512,
                    'validCount': 512, 'invalidCount': 0, 'duplicateCount': 0,
                    'totalCount': 512, 'checkedCount': 512, 'scopeComplete': True,
                    'poolComplete': True, 'authoritativeIps': scope_ips,
                    'config': {'ipType': 'ipv4', 'budget': 512}
                }
            })
        (status / 'status.json').write_text(json.dumps(cached))
        (tools / 'uci').write_text(
            '#!/bin/sh\n'
            'case "$*" in\n'
            '  *"show cf_ip.main"*) exit 0 ;;\n'
            '  *"get cf_ip.main.enabled"*) echo 0 ;;\n'
            '  *"get cf_ip.main.bypass_proxy"*) echo 1 ;;\n'
            '  *"get cf_ip.main.ip_type"*) echo ipv4 ;;\n'
            '  *"get cf_ip.main.candidate_budget"*) echo 512 ;;\n'
            '  *"get cf_ip.hosts.enabled"*) echo 0 ;;\n'
            '  *) echo "" ;;\n'
            'esac\n')
        (tools / 'uci').chmod(0o755)
        if nft_mode == 'native':
            quoted = NATIVE_JSON.replace("'", "'\\''")
            nft_body = ('#!/bin/sh\necho "nft $*" >>"$CFIP_TEST_CALLS"\ncase "$*" in\n'
                        '  "-j list ruleset") printf %s \'' + quoted + '\' ;;\n'
                        '  *) exit 1 ;;\nesac\n')
        else:
            nft_body = '#!/bin/sh\necho "nft $*" >>"$CFIP_TEST_CALLS"\nexit 1\n'
        (tools / 'nft').write_text(nft_body)
        (tools / 'nft').chmod(0o755)
        (tools / 'ip').write_text(
            '#!/bin/sh\n'
            'echo "ip $*" >>"$CFIP_TEST_CALLS"\n'
            'case "$*" in\n'
            '  *"route get"*) for target in "$@"; do case "$target" in *.*.*.*) echo "$target via 10.0.0.1 dev eth0 src 10.0.0.2"; exit 0;; esac; done; exit 1 ;;\n'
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
        return root, status, runtime, init, tools, scope_ips

    def run_worker(root, status, runtime, init, tools, mode, scope_ips):
        worker = root / ('worker-%s.sh' % mode)
        if mode == 'status':
            body = 'cmd_status\n'
        else:
            body = ('export CFIP_MEASUREMENT_CANDIDATE_IPS="%s"\n'
                    'export CFIP_MEASUREMENT_SCOPE_COMPLETE=true\n'
                    'export CFIP_MEASUREMENT_POOL_COMPLETE=true\n'
                    'export CFIP_MEASUREMENT_TOTAL_COUNT=%d\n'
                    'cfip_dp_resolve >/dev/null || true\n'
                    'cfip_dp_json_from_globals\n') % (','.join(scope_ips), len(scope_ips))
        worker.write_text(
            'source "$CFIP_TEST_CLI"\n'
            'SCRIPT_VERSION=fixture-current\n'
            'PACKAGE_RELEASE=fixture-release\n'
            'CFIP_WORK_DIR="$CFIP_TEST_WORK"\n' + body)
        calls = root / ('calls-%s.log' % mode)
        calls.write_text('')
        env = dict(os.environ)
        env.update({
            'PATH': str(tools) + ':' + os.environ.get('PATH', ''),
            'CFIP_TEST_CLI': str(CLI),
            'CFIP_TEST_WORK': str(root / 'work'),
            'CFIP_TEST_CALLS': str(calls),
            'CFIP_LIB_DIR': str(ROOT / 'package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip'),
            'CFIP_STATUS_DIR': str(status),
            'CFIP_RUNTIME_DIR': str(runtime),
            'CFIP_INIT_DIR': str(init),
            'CFIP_LOG_FILE': str(root / 'log'),
        })
        run = subprocess.run([BASH, str(worker)], env=env, capture_output=True,
                             text=True, timeout=120)
        return run, calls.read_text()

    def run_case(name, nft_mode, complete_scope=False):
        root, status, runtime, init, tools, scope_ips = build_fixture(name, nft_mode, complete_scope)
        try:
            # --- cheap status -------------------------------------------------
            run, calls = run_worker(root, status, runtime, init, tools, 'status', scope_ips)
            assert run.returncode == 0, run.stderr
            data = json.loads(run.stdout)
            current = data.get('measurementPathCurrent')
            last = data.get('measurementPathLastRun')
            primary = data.get('measurementPath')
            assert last.get('checkedAt') == 100, 'diagnostic timestamp replaced the last run'
            assert isinstance(current, dict), 'measurementPathCurrent missing'
            assert isinstance(last, dict) and last.get('proven') is True, \
                'last-run evidence is missing or not marked historical'
            # Structural gate: a plain status read performs no ruleset snapshot
            # and no per-candidate route query.
            assert calls == '', 'status ran network inventory commands: %r' % calls[-400:]
            assert current.get('proven') is not True, \
                'stored evidence was reported as a live proof: %r' % current
            assert current.get('evidence') in ('stored', 'stored_config_changed'), current.get('evidence')
            assert primary.get('proven') is not True, \
                'historical proven=true covered the current object: %r' % primary
            if complete_scope:
                assert data.get('measurementScopeComplete') is True, \
                    'complete current-run evidence was not accepted'
                assert data.get('measurementScopeCheckedCount') == 512
                assert data.get('measurementScopeSource') == 'run_pool'
                assert isinstance(data.get('measurementScopeId'), str) and data.get(
                    'measurementScopeId'), 'selected scope has no stable identity'
                assert data.get('measurementScope') == scope_ips[:512], \
                    'selected scope addresses changed in CLI status output'
            else:
                assert data.get('measurementScopeComplete') is False
                assert data.get('measurementScopeLimitedHistory') is True

            # --- authoritative resolver ---------------------------------------
            run2, calls2 = run_worker(root, status, runtime, init, tools, 'resolve', scope_ips)
            assert run2.returncode == 0, run2.stderr
            resolved = json.loads(run2.stdout)
            if nft_mode == 'native':
                assert resolved.get('proven') is True, \
                    'readable direct ruleset with complete scope was not proven: %r' % resolved
                assert resolved.get('mode') in ('native', 'identity'), resolved.get('mode')
            else:
                assert resolved.get('proven') is not True, \
                    'unreadable inventory was reported as a proven path'
                assert resolved.get('reason') in ('firewall_inventory_unavailable',
                                                  'rule_inventory_unreadable',
                                                  'legacy_inventory_unreadable'), \
                    'unexpected resolver reason: %r' % resolved.get('reason')
            assert calls2 != '', 'the authoritative resolver did not inspect the live inventory'
            results.append({'case': name, 'status': 'PASS',
                            'status_inventory_calls': 0,
                            'resolver_inventory_calls': len(calls2.splitlines())})
        except (AssertionError, ValueError) as error:
            failures.append('%s: %s' % (name, error))
            results.append({'case': name, 'status': 'FAIL', 'error': str(error),
                            'stdout': (run.stdout or '')[-1200:], 'stderr': (run.stderr or '')[-800:]})

    run_case('unreadable-inventory', 'fail')
    run_case('readable-direct-legacy-scope', 'native')
    run_case('readable-direct-complete-scope', 'native', complete_scope=True)

print(json.dumps({'status': 'FAIL' if failures else 'PASS',
                  'scope': 'cheap status vs authoritative resolver and commit contract',
                  'results': results, 'failures': failures}, indent=2))
raise SystemExit(bool(failures))
