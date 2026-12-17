#!/usr/bin/env python3
"""Host-function-level cf-ip-auto-v2 --status benchmarks, not ubus RPC."""
import json, os, pathlib, re, subprocess, time

OUT = pathlib.Path('/tmp/cfi-perf-results/status-formal2')
OUT.mkdir(parents=True, exist_ok=True)
CPU = sorted(os.sched_getaffinity(0))[0]

def tv(path):
    text = path.read_text(errors='replace')
    def val(label, default='0'):
        m = re.search(r'^\s*' + re.escape(label) + r':\s*(.+)$', text, re.M)
        return m.group(1).strip() if m else default
    w = val('Elapsed (wall clock) time (h:mm:ss or m:ss)')
    p = [float(x) for x in w.split(':')]
    sec = p[0]*60+p[1] if len(p)==2 else p[0]*3600+p[1]*60+p[2]
    return {'wallS':sec, 'userS':float(val('User time (seconds)','nan')),
            'systemS':float(val('System time (seconds)','nan')),
            'cpuPercent':float(val('Percent of CPU this job got','nan').rstrip('%')),
            'maxRssKiB':int(val('Maximum resident set size (kbytes)'))}

def main():
    rows=[]
    for rep in range(1,6):
        for budget in (128,512):
            for history in ('empty','full'):
                versions=('baseline','final') if rep%2 else ('final','baseline')
                for version in versions:
                    name=f'{version}-{history}-{budget}'
                    work=OUT/'runs'/name/f'r{rep}'
                    work.mkdir(parents=True,exist_ok=True)
                    out,err,tp=work/'out.json',work/'stderr.txt',work/'time.txt'
                    env=os.environ.copy()
                    env.update(CFIP_PERF_ROOT=f'/tmp/cfi-perf-{version}',
                               CFIP_PERF_BUDGET=str(budget),CFIP_PERF_HISTORY=history,
                               CFIP_PERF_WORK=str(work))
                    cmd=['/usr/bin/time','-v','-o',str(tp),'taskset','-c',str(CPU),
                         'env',f'CFIP_PERF_ROOT={env["CFIP_PERF_ROOT"]}',
                         f'CFIP_PERF_BUDGET={budget}',f'CFIP_PERF_HISTORY={history}',
                         f'CFIP_PERF_WORK={work}',
                         'bash','/tmp/cfi-perf-harness/status-case.sh']
                    with out.open('w') as so, err.open('w') as se:
                        cp=subprocess.run(cmd,stdout=so,stderr=se,env=env,text=True,timeout=180)
                    row={'version':version,'history':history,'budget':budget,'rep':rep,
                         'rc':cp.returncode,'work':str(work),'responseBytes':out.stat().st_size}
                    if tp.exists(): row.update(tv(tp))
                    try:
                        data=json.loads(out.read_text())
                        path=data.get('measurementPathCurrent') or {}
                        scope=data.get('measurementScope') or []
                        row.update(mode=path.get('mode'),reason=path.get('reason'),
                                   proven=path.get('proven'),scopeLen=len(scope),
                                   scopeComplete=data.get('measurementScopeComplete'),
                                   markApplicability=(data.get('markCapability') or {}).get('applicability'),
                                   configValid=data.get('configValid'))
                        # The stored/output history array is unchanged by both
                        # versions; baseline 512 resolver truncation is checked
                        # separately with execve route-get traces.
                        expected_scope=0 if history=='empty' else budget
                        errors=[]
                        if cp.returncode: errors.append(f'rc={cp.returncode}')
                        if row['mode']!='native': errors.append('mode')
                        if history=='empty' and row['reason']!='candidate_scope_pending': errors.append('empty reason')
                        if history=='full' and row['proven'] is not True: errors.append('not proven')
                        if row['scopeLen']!=expected_scope: errors.append(f"scope={row['scopeLen']}!={expected_scope}")
                        if history=='full' and version=='final' and row['scopeComplete'] is not True: errors.append('incomplete')
                        if row['configValid'] is False: errors.append('config invalid')
                        row['validationErrors']=errors
                    except Exception as e:
                        row['validationErrors']=[f'JSON: {e}']
                    row['valid']=not row['validationErrors'] and row.get('maxRssKiB',0)>0
                    rows.append(row)
                    with (OUT/'measurements.jsonl').open('a') as f:
                        f.write(json.dumps(row,separators=(',',':'))+'\n')
                    print(f"{version:8} {history:5} {budget} r{rep} valid={row['valid']} "
                          f"wall={row.get('wallS')} rss={row.get('maxRssKiB')} scope={row.get('scopeLen')} "
                          f"path={row.get('mode')}/{row.get('reason')} errors={row['validationErrors']}",flush=True)
    summary={}
    for row in rows:
        k=(row['version'],row['history'],row['budget'])
        summary.setdefault(k,[]).append(row)
    print('\nSUMMARY (valid samples)',flush=True)
    for k,rs in summary.items():
        good=[r for r in rs if r['valid']]
        print(k,'valid',len(good),'/',len(rs),
              'wall',[r['wallS'] for r in good], 'rss',[r['maxRssKiB'] for r in good],flush=True)

if __name__=='__main__': main()
