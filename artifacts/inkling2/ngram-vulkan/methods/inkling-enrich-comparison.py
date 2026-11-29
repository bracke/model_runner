from pathlib import Path
import json,re,sys
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan';name=sys.argv[1];path=o/(name+'-evidence.json');v=json.load(open(path));assert v['status']=='passed';log=(o/(name+'.stderr')).read_text()
p=r'  turn\s+(\d+):\s*(\d+) new prompt tokens of\s*(\d+), ([0-9.]+) s reading them,\s*(\d+) generated in ([0-9.]+) s'
turns={int(m[1]):{'new_prompt_tokens':int(m[2]),'prompt_tokens':int(m[3]),'reused_prompt_tokens':int(m[3])-int(m[2]),'prefill_seconds':float(m[4]),'generated_tokens':int(m[5]),'decode_seconds':float(m[6])}for m in re.finditer(p,log)}
assert len(turns)==len(v['rows'])
for row in v['rows']:row.update(turns[row['turn']])
for i in range(0,len(v['rows']),4):
 rows=v['rows'][i+1:i+4];assert len({(x['digest'],x['generated_tokens'])for x in rows})==1
v['output_equivalence']=True;v['limitations']=['Repository-derived timing prompts, not verified autonomous task completions.','One measured turn per mode/scenario; no repeatability estimate.','Native plain/speculative output agreement is self-consistency, not independent full-checkpoint conformance.','First emitted text latency includes output buffering and is not necessarily first-token latency.']
time=(o/(name+'.time')).read_text();m=re.search(r'Maximum resident set size \(kbytes\): (\d+)',time)
if m:v['maximum_rss_kib']=int(m[1]);v['maximum_rss_gib']=round(int(m[1])/1024/1024,3)
v['raw_logs']=[str((o/(name+'.'+x)).relative_to(r))for x in ['stdout','stderr','time']];path.write_text(json.dumps(v,indent=2)+'\n');print(name,'rows',len(v['rows']),'equal output counts/digests',flush=True)
