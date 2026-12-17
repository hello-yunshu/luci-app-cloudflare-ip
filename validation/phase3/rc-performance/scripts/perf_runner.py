#!/usr/bin/env python3
"""Sequential CFI resolver benchmark runner; no network or product changes."""
import argparse, collections, json, os, pathlib, re, subprocess, sys, time

BASE = pathlib.Path('/tmp/cfi-perf-results')
CASES = {'native': 'daddr_scope', 'identity': 'openclash', 'mark': 'mark_only'}
EXPECTED = {'native': ('native', 'direct_egress'),
            'identity': ('identity', 'openclash_exempt_identity'),
            'mark': ('mark', 'socket_mark_exempt')}

def time_values(path):
    text = path.read_text(errors='replace')
    def number(label, default=None):
        m = re.search(r'^\s*' + re.escape(label) + r':\s*(.+)$', text, re.M)
        return m.group(1).strip() if m else default
    wall = number('Elapsed (wall clock) time (h:mm:ss or m:ss)', '0:0')
    parts = [float(x) for x in wall.split(':')]
    seconds = parts[0] * 60 + parts[1] if len(parts) == 2 else parts[0] * 3600 + parts[1] * 60 + parts[2]
    return {
        'wallS': seconds,
        'userS': float(number('User time (seconds)', 'nan')),
        'systemS': float(number('System time (seconds)', 'nan')),
        'cpuPercent': float(number('Percent of CPU this job got', 'nan').rstrip('%')),
        'maxRssKiB': int(number('Maximum resident set size (kbytes)', '0')),
        'minorFaults': int(number('Minor (reclaiming a fault) page faults', '0')),
        'majorFaults': int(number('Major (requiring I/O) page faults', '0')),
    }

def validate(case, budget, result, version):
    errors = []
    mode, reason = EXPECTED[case]
    if result.get('mode') != mode: errors.append(f"mode={result.get('mode')}")
    if result.get('reason') != reason: errors.append(f"reason={result.get('reason')}")
    if result.get('proven') is not True: errors.append('not proven')
    if result.get('scopeCount') != budget: errors.append(f"scopeCount={result.get('scopeCount')}")
    if version == 'final' and result.get('scopeComplete') is not True:
        errors.append('scope incomplete')
    if version == 'final' and result.get('routeChecked') != budget:
        errors.append(f"routeChecked={result.get('routeChecked')}")
    if version == 'final' and case == 'mark':
        a = result.get('markAnalysis') or {}
        if a.get('applicability') != 'candidate_verified': errors.append('mark not candidate_verified')
        if a.get('checkedCount') != budget or a.get('totalCount') != budget: errors.append('mark analysis scope mismatch')
    return errors

def sample(version, case_name, budget, rep, outroot, cpu):
    fixture = CASES[case_name]
    name = f'{version}-{case_name}-{budget}'
    work = outroot / 'runs' / name / f'r{rep}'
    work.mkdir(parents=True, exist_ok=True)
    out = work / 'out.json'
    err = work / 'stderr.txt'
    tp = work / 'time.txt'
    env = os.environ.copy()
    env.update(CFIP_PERF_ROOT=f'/tmp/cfi-perf-{version}', CFIP_PERF_CASE=fixture,
               CFIP_PERF_BUDGET=str(budget),
               CFIP_PERF_FIXTURES=f'/tmp/cfi-perf-{version}/tests/fixtures/measurement-direct-path',
               CFIP_PERF_WORK=str(work), CFIP_PERF_ACTION='capture')
    cmd = ['/usr/bin/time', '-v', '-o', str(tp), 'taskset', '-c', str(cpu),
           'env', f'CFIP_PERF_ROOT={env["CFIP_PERF_ROOT"]}',
           f'CFIP_PERF_CASE={fixture}', f'CFIP_PERF_BUDGET={budget}',
           f'CFIP_PERF_FIXTURES={env["CFIP_PERF_FIXTURES"]}',
           f'CFIP_PERF_WORK={work}', 'CFIP_PERF_ACTION=capture',
           'bash', '/tmp/cfi-perf-harness/run-case.sh']
    started = time.time()
    with out.open('w') as so, err.open('w') as se:
        cp = subprocess.run(cmd, stdout=so, stderr=se, text=True, timeout=300)
    row = {'schemaVersion': 1, 'version': version, 'case': case_name, 'budget': budget,
           'rep': rep, 'rc': cp.returncode, 'work': str(work), 'hostWallEpoch': started}
    try:
        result = json.loads(out.read_text())
        row['result'] = result
        row['validationErrors'] = validate(case_name, budget, result, version)
    except Exception as e:
        row['validationErrors'] = [f'output parse: {e}']
    if tp.exists(): row.update(time_values(tp))
    row['valid'] = cp.returncode == 0 and not row['validationErrors'] and row.get('maxRssKiB', 0) > 0
    return row

def parse_trace(path):
    counts = collections.Counter(); failed = collections.Counter(); route_get = 0
    for line in path.read_text(errors='replace').splitlines():
        m = re.search(r'execve\("([^"]+)", \[(.*?)\], .*\) = (-?\d+)', line)
        if not m: continue
        exe, args, rc = m.groups()
        program = os.path.basename(exe)
        if rc == '0': counts[program] += 1
        else:
            failed[program] += 1
            continue
        if program == 'ip' and re.search(r'"route", "get"', '[' + args + ']'):
            route_get += 1
    return {'successfulExecve': dict(sorted(counts.items())),
            'failedExecve': dict(sorted(failed.items())), 'routeGet': route_get,
            'totalSuccessful': sum(counts.values())}

def trace_sample(version, case_name, budget, outroot):
    fixture = CASES[case_name]
    work = outroot / 'traces' / f'{version}-{case_name}-{budget}'
    work.mkdir(parents=True, exist_ok=True)
    out, err, trace = work/'out.json', work/'stderr.txt', work/'execve.trace'
    env = os.environ.copy()
    env.update(CFIP_PERF_ROOT=f'/tmp/cfi-perf-{version}', CFIP_PERF_CASE=fixture,
               CFIP_PERF_BUDGET=str(budget),
               CFIP_PERF_FIXTURES=f'/tmp/cfi-perf-{version}/tests/fixtures/measurement-direct-path',
               CFIP_PERF_WORK=str(work), CFIP_PERF_ACTION='capture')
    cmd = ['strace', '-f', '-qq', '-e', 'trace=execve', '-o', str(trace),
           'env', f'CFIP_PERF_ROOT={env["CFIP_PERF_ROOT"]}', f'CFIP_PERF_CASE={fixture}',
           f'CFIP_PERF_BUDGET={budget}', f'CFIP_PERF_FIXTURES={env["CFIP_PERF_FIXTURES"]}',
           f'CFIP_PERF_WORK={work}', 'CFIP_PERF_ACTION=capture',
           'bash', '/tmp/cfi-perf-harness/run-case.sh']
    with out.open('w') as so, err.open('w') as se:
        cp = subprocess.run(cmd, stdout=so, stderr=se, env=env, text=True, timeout=300)
    result = {}
    try: result = json.loads(out.read_text())
    except Exception: pass
    errors = validate(case_name, budget, result, version) if result else ['no JSON']
    parsed = parse_trace(trace) if trace.exists() else {}
    row = {'version': version, 'case': case_name, 'budget': budget, 'rc': cp.returncode,
           'valid': cp.returncode == 0 and not errors, 'validationErrors': errors,
           'trace': str(trace), 'result': result, **parsed}
    return row

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--reps', type=int, default=5)
    ap.add_argument('--tag', default='formal1')
    ap.add_argument('--trace-only', action='store_true')
    ap.add_argument('--measure-only', action='store_true')
    ap.add_argument('--budgets', default='128,512')
    args = ap.parse_args()
    outroot = BASE / args.tag
    outroot.mkdir(parents=True, exist_ok=True)
    cpus = sorted(os.sched_getaffinity(0))
    cpu = cpus[0]
    print(f'cpu={cpu} allowed={cpus}', flush=True)
    versions = ['baseline', 'final']
    budgets = [int(x) for x in args.budgets.split(',')]
    if not args.trace_only:
        path = outroot / 'measurements.jsonl'
        with path.open('a') as mf:
            for rep in range(1, args.reps + 1):
                for budget in budgets:
                    cases = list(CASES)
                    if rep % 2 == 0: cases.reverse()
                    for case in cases:
                        for version in (versions if rep % 2 else versions[::-1]):
                            row = sample(version, case, budget, rep, outroot, cpu)
                            mf.write(json.dumps(row, separators=(',', ':')) + '\n'); mf.flush()
                            r = row.get('result', {})
                            print(f"{version:8} {case:8} {budget} r{rep} valid={row['valid']} "
                                  f"capture={r.get('captureMs')} wall={row.get('wallS')} "
                                  f"rss={row.get('maxRssKiB')} errors={row['validationErrors']}", flush=True)
    if not args.measure_only:
        path = outroot / 'traces.jsonl'
        with path.open('a') as tf:
            for budget in budgets:
                for case in CASES:
                    for version in versions:
                        row = trace_sample(version, case, budget, outroot)
                        tf.write(json.dumps(row, separators=(',', ':')) + '\n'); tf.flush()
                        print(f"TRACE {version} {case} {budget} valid={row['valid']} "
                              f"ip={row.get('successfulExecve',{}).get('ip')} "
                              f"routeGet={row.get('routeGet')} awk={row.get('successfulExecve',{}).get('awk')} "
                              f"jq={row.get('successfulExecve',{}).get('jq')} errors={row['validationErrors']}", flush=True)

if __name__ == '__main__':
    main()
