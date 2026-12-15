#!/usr/bin/env python3
"""One execve trace per status/history/budget/version for route scope counts."""
import collections, json, os, pathlib, re, subprocess
OUT=pathlib.Path('/tmp/cfi-perf-results/status-traces1'); OUT.mkdir(parents=True,exist_ok=True)

def parse(path):
    c=collections.Counter(); route=0
    for line in path.read_text(errors='replace').splitlines():
        m=re.search(r'execve\("([^"]+)", \[(.*?)\], .*\) = (-?\d+)',line)
        if not m: continue
        exe,args,rc=m.groups(); p=os.path.basename(exe)
        if rc=='0': c[p]+=1
        else: continue
        if p=='ip' and re.search(r'"route", "get"','['+args+']'): route+=1
    return {'successfulExecve':dict(sorted(c.items())),'routeGet':route,
            'totalSuccessful':sum(c.values())}

def main():
    for budget in (128,512):
        for history in ('empty','full'):
            for version in ('baseline','final'):
                work=OUT/f'{version}-{history}-{budget}'; work.mkdir(parents=True,exist_ok=True)
                trace=work/'execve.trace'; out=work/'out.json'; err=work/'stderr.txt'
                env=os.environ.copy(); env.update(CFIP_PERF_ROOT=f'/tmp/cfi-perf-{version}',
                    CFIP_PERF_BUDGET=str(budget),CFIP_PERF_HISTORY=history,CFIP_PERF_WORK=str(work))
                cmd=['strace','-f','-qq','-e','trace=execve','-o',str(trace),
                     'env',f'CFIP_PERF_ROOT={env["CFIP_PERF_ROOT"]}',f'CFIP_PERF_BUDGET={budget}',
                     f'CFIP_PERF_HISTORY={history}',f'CFIP_PERF_WORK={work}',
                     'bash','/tmp/cfi-perf-harness/status-case.sh']
                with out.open('w') as so,err.open('w') as se:
                    cp=subprocess.run(cmd,stdout=so,stderr=se,env=env,timeout=180)
                row={'version':version,'history':history,'budget':budget,'rc':cp.returncode,
                     **parse(trace),'trace':str(trace)}
                with (OUT/'traces.jsonl').open('a') as f: f.write(json.dumps(row)+'\n')
                print(version,history,budget,'rc',cp.returncode,'routeGet',row['routeGet'],
                      'jq',row['successfulExecve'].get('jq'),'total',row['totalSuccessful'],flush=True)
if __name__=='__main__': main()
