#!/usr/bin/env python3
"""Summarize CFI benchmark JSONL without inventing missing samples."""
import collections, json, statistics, sys, pathlib

def median(xs):
    return statistics.median(xs) if xs else None

def rng(xs):
    return [min(xs), max(xs)] if xs else None

def load(path):
    return [json.loads(x) for x in pathlib.Path(path).read_text().splitlines() if x.strip()]

def resolver(path):
    rows=load(path); groups=collections.defaultdict(list)
    for r in rows:
        if r.get('valid'):
            groups[(r['version'],r['case'],r['budget'])].append(r)
    out=[]
    for key,rs in sorted(groups.items()):
        cap=[r['result']['captureMs'] for r in rs]
        wall=[r.get('wallS') for r in rs if r.get('wallS') is not None]
        user=[r.get('userS') for r in rs if r.get('userS') is not None]
        system=[r.get('systemS') for r in rs if r.get('systemS') is not None]
        rss=[r.get('maxRssKiB') for r in rs if r.get('maxRssKiB')]
        cpu=[r.get('cpuPercent') for r in rs if r.get('cpuPercent') is not None]
        out.append({'version':key[0],'case':key[1],'budget':key[2],'n':len(rs),
          'captureMsMedian':median(cap),'captureMsRange':rng(cap),
          'wallSMedian':median(wall),'wallSRange':rng(wall),
          'userSMedian':median(user),'systemSMedian':median(system),
          'maxRssKiBMedian':median(rss),'maxRssKiBRange':rng(rss),
          'cpuPercentMedian':median(cpu),
          'mode':rs[0]['result'].get('mode'),'reason':rs[0]['result'].get('reason'),
          'proven':rs[0]['result'].get('proven'),
          'markApplicability':(rs[0]['result'].get('markAnalysis') or {}).get('applicability'),
          'samples':[{'rep':r['rep'],'captureMs':r['result']['captureMs'],'wallS':r.get('wallS'),
                      'userS':r.get('userS'),'systemS':r.get('systemS'),'rssKiB':r.get('maxRssKiB')}
                     for r in rs]})
    return out

def traces(path):
    rows=load(path); selected={}
    for r in rows:
        if not r.get('valid'): continue
        # A stopped pilot runner and the formal runner can both append the same
        # key. Keep the last complete record; retain all raw JSONL rows.
        selected[(r['version'],r['case'],r['budget'])]=r
    out=[]
    for r in sorted(selected.values(),key=lambda x:(x['case'],x['budget'],x['version'])):
        c=r.get('successfulExecve',{})
        out.append({'version':r['version'],'case':r['case'],'budget':r['budget'],
          'routeGet':r.get('routeGet'),'ip':c.get('ip',0),'jq':c.get('jq',0),
          'awk':c.get('awk',0),'sed':c.get('sed',0),'grep':c.get('grep',0),
          'sort':c.get('sort',0),'sha256sum':c.get('sha256sum',0),
          'probeExec':c.get('probe-exec',0),'totalSuccessful':r.get('totalSuccessful'),
          'allByProgram':c})
    return out

def status(path):
    rows=load(path); groups=collections.defaultdict(list)
    for r in rows:
        if r.get('valid'): groups[(r['version'],r['history'],r['budget'])].append(r)
    out=[]
    for key,rs in sorted(groups.items()):
        wall=[r['wallS'] for r in rs]; rss=[r['maxRssKiB'] for r in rs]
        user=[r['userS'] for r in rs]; system=[r['systemS'] for r in rs]
        out.append({'version':key[0],'history':key[1],'budget':key[2],'n':len(rs),
          'wallSMedian':median(wall),'wallSRange':rng(wall),
          'userSMedian':median(user),'systemSMedian':median(system),
          'rssKiBMedian':median(rss),'rssKiBRange':rng(rss),
          'responseBytesMedian':median([r['responseBytes'] for r in rs]),
          'samples':[{'rep':r['rep'],'wallS':r['wallS'],'userS':r['userS'],
                      'systemS':r['systemS'],'rssKiB':r['maxRssKiB']} for r in rs]})
    return out

if __name__=='__main__':
    kind=sys.argv[1]
    fn={'resolver':resolver,'traces':traces,'status':status}[kind]
    print(json.dumps(fn(sys.argv[2]),indent=2))
