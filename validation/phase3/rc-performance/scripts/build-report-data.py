#!/usr/bin/env python3
import json, pathlib, statistics, collections
R=pathlib.Path('/tmp/cfi-perf-results')
out={}
for kind,rel in [('resolver','formal1/measurements.jsonl'),('status','status-formal2/measurements.jsonl')]:
 rows=[json.loads(x) for x in (R/rel).read_text().splitlines() if x.strip()]
 good=[r for r in rows if r.get('valid')]
 out[kind]={'total':len(rows),'valid':len(good),'invalid':len(rows)-len(good)}
 groups=collections.defaultdict(list)
 for r in good:
  if kind=='resolver': k=(r['version'],r['case'],r['budget']); value=r['result']['captureMs']
  else: k=(r['version'],r['history'],r['budget']); value=r['wallS']
  groups[k].append((value,r))
 table=[]
 for k,vals in sorted(groups.items()):
  values=[v for v,_ in vals]
  row={'key':k,'n':len(values),'median':statistics.median(values),'min':min(values),'max':max(values)}
  rr=vals[0][1]
  if kind=='resolver':
   row.update(rssMedian=statistics.median([r['maxRssKiB'] for _,r in vals]),
              rssMin=min(r['maxRssKiB'] for _,r in vals),rssMax=max(r['maxRssKiB'] for _,r in vals),
              wallMedian=statistics.median([r['wallS'] for _,r in vals]),
              userMedian=statistics.median([r['userS'] for _,r in vals]),
              systemMedian=statistics.median([r['systemS'] for _,r in vals]),
              cpuMedian=statistics.median([r['cpuPercent'] for _,r in vals]),
              mode=rr['result']['mode'],reason=rr['result']['reason'],
              applicability=(rr['result'].get('markAnalysis') or {}).get('applicability'))
  else:
   row.update(rssMedian=statistics.median([r['maxRssKiB'] for _,r in vals]),
              rssMin=min(r['maxRssKiB'] for _,r in vals),rssMax=max(r['maxRssKiB'] for _,r in vals),
              responseBytes=rr['responseBytes'],scopeLen=rr.get('scopeLen'),
              scopeComplete=rr.get('scopeComplete'))
  table.append(row)
 out[kind]['groups']=table

trace_path=R/'formal1/traces.jsonl'
if trace_path.exists():
 selected={}
 for line in trace_path.read_text().splitlines():
  r=json.loads(line)
  if r.get('valid'): selected[(r['version'],r['case'],r['budget'])]=r
 out['resolverTrace']=[]
 for (version,case,budget),r in sorted(selected.items()):
  c=r.get('successfulExecve',{})
  out['resolverTrace'].append({'version':version,'case':case,'budget':budget,
    'routeGet':r.get('routeGet'),'ip':c.get('ip',0),'awk':c.get('awk',0),
    'sed':c.get('sed',0),'jq':c.get('jq',0),'grep':c.get('grep',0),
    'totalSuccessful':r.get('totalSuccessful'),'trace':r.get('trace')})

status_trace=R/'status-traces1/traces.jsonl'
if status_trace.exists():
 out['statusTrace']=[json.loads(x) for x in status_trace.read_text().splitlines() if x.strip()]
owrt=R/'openwrt/summary.json'
if owrt.exists(): out['openwrt']=json.loads(owrt.read_text())
identity9912=R/'identity9912-result.json'
if identity9912.exists(): out['identity9912']=json.loads(identity9912.read_text())
print(json.dumps(out,indent=2))
