#!/usr/bin/env python3
"""Guard the CFIP export-allowlist helper against per-variable subshell forks.

Running --path-check calls cfip_export_cfip_env many times.  A command
substitution inside the allowlist loop forks once per variable and made a
128-candidate path check take tens of seconds.
"""
import os
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
COMMON = ROOT / "package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"

BEHAVIOR = r'''
set -euo pipefail
source "$1"
cfip_export_cfip_env
CFIP_CANDIDATE_BUDGET=keep
export CFIP_CANDIDATE_BUDGET
CFIP_VERBOSE=added
CFIP_NOT_ALLOWLISTED_TEST=private
export CFIP_NOT_ALLOWLISTED_TEST
export CFIP_DP_SCOPE_JSON='[]'
if [[ "$(declare -p CFIP_VERBOSE 2>/dev/null)" == *-x* ]]; then echo 'FAIL unexported var was already exported'; exit 1; fi
cfip_export_cfip_env
[[ "$(declare -p CFIP_CANDIDATE_BUDGET 2>/dev/null)" == *-x* ]] || { echo 'FAIL exported var lost x'; exit 1; }
[[ "$(declare -p CFIP_VERBOSE 2>/dev/null)" == *-x* ]] || { echo 'FAIL allowlisted var not exported'; exit 1; }
[[ "$(declare -p CFIP_DP_SCOPE_JSON 2>/dev/null)" != *-x* ]] || { echo 'FAIL never-export var stayed exported'; exit 1; }
[[ "$(bash -c 'printf "%s" "${CFIP_CANDIDATE_BUDGET:+$CFIP_CANDIDATE_BUDGET}"')" == keep ]]
[[ "$(bash -c 'printf "%s" "${CFIP_VERBOSE:+$CFIP_VERBOSE}"')" == added ]]
[[ -z "$(bash -c 'printf "%s" "${CFIP_DP_SCOPE_JSON+x}"')" ]]
# A child shell that lost the Bash arrays still carries the CSV mirrors.
bash -c '
set -euo pipefail
unset CFIP_ENV_EXPORT_ALLOWLIST CFIP_ENV_NEVER_EXPORT
source "$1"
CFIP_VERBOSE=from_csv
export CFIP_DP_SCOPE_JSON="[]"
cfip_export_cfip_env
[[ "$(declare -p CFIP_VERBOSE)" == *-x* ]]
[[ "$(declare -p CFIP_DP_SCOPE_JSON)" != *-x* ]]
' child "$1"
'''

TIMING = r'''
set -euo pipefail
source "$1"
CFIP_VERBOSE=timed
for _ in $(seq 1 100); do cfip_export_cfip_env; done
'''


def run(script, env=None):
    return subprocess.run(["bash", "-c", script, "case", str(COMMON)], capture_output=True, text=True,
                          env=env, timeout=60)


def main():
    behavior = run(BEHAVIOR)
    if behavior.returncode != 0:
        print("FAIL env export allowlist behavior: %s %s" % (behavior.stdout, behavior.stderr))
        return 1
    env = dict(os.environ)
    env["CFIP_VERBOSE"] = "inherited"
    start = time.monotonic()
    timed = run(TIMING, env=env)
    elapsed = time.monotonic() - start
    if timed.returncode != 0:
        print("FAIL env export timing run: %s %s" % (timed.stdout, timed.stderr))
        return 1
    if elapsed >= 5.0:
        print("FAIL cfip_export_cfip_env 100 calls took %.2fs (subshell regression?)" % elapsed)
        return 1
    print("PASS env export allowlist preserves attributes and avoids per-variable forks (%.2fs / 100 calls)" % elapsed)
    return 0


if __name__ == "__main__":
    sys.exit(main())
