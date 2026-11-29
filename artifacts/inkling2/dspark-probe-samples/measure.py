from pathlib import Path
import json,hashlib,subprocess,re,time,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/dspark-probe-samples';p=o/'measurement';p.mkdir(exist_ok=False)
read=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();now=lambda:datetime.datetime.now(datetime.timezone.utc).isoformat()
s=read(o/'previous-selection.json');q=read(o/'qualification/evidence.json');pins=read(o/'candidate/binary-sha256.json')
assert q['status']=='passed'and q['total']==97 and q['binary_sha256']==pins['tests/bin/tests']
assert all(h(r/f)==v for f,v in read(o/'candidate/source-sha256.json').items())
assert all(h(o/'candidate'/f)==v and h(r/f)==v for f,v in pins.items())
assert all(h(r/'artifacts/inkling2/obj/pgo-current/pgo-data'/f)==v for f,v in read(r/'artifacts/inkling2/pgo-current/profile-sha256.json').items())
base=s['current_dspark_measurement'];args=base['command'][base['command'].index('speed'):]
unit='inkling-dspark-probe-samples-speed';cmd=['systemd-run','--user','--scope','--quiet','--unit',unit,'-p','MemoryMax=20G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(p/'cpu.time'),str(o/'candidate/tests/bin/tests')]+args
v={'status':'running','started_at':now(),'command':cmd,'binary_sha256':pins['tests/bin/tests'],'protocol':'Same 2048/512 DSpark protocol as the saved PGO-enabled control. One warmup plus one measured pass. CPU8, batch128, int8, IQ3_S/Q4T, context2688, seven proposals, no repack or prefix cache; 20GiB scope, swap0, existing host-idle guard. No other build/test/model job.'};save(p/'evidence.json',v);print('Starting one warmup plus one measured DSpark winning-interval pass; PGO retained.',flush=True)
start=time.monotonic();peak=0;cg=None
with(p/'cpu.stdout').open('wb')as out,(p/'cpu.stderr').open('wb')as err:
 job=subprocess.Popen(cmd,cwd=r,stdout=out,stderr=err)
 while job.poll()is None:
  time.sleep(5)
  if cg is None:
   z=subprocess.run(['systemctl','--user','show',unit+'.scope','--property=ControlGroup','--value'],capture_output=True,text=True)
   if z.returncode==0 and z.stdout.strip():cg=Path('/sys/fs/cgroup')/z.stdout.strip().lstrip('/')
  if cg is not None:
   try:peak=max(peak,int((cg/'memory.peak').read_text()))
   except(OSError,ValueError):pass
  if time.monotonic()-start>1500:
   subprocess.run(['systemctl','--user','kill','--signal=TERM',unit+'.scope'],capture_output=True);raise RuntimeError('Timeout; inspect retained logs. No automatic retry.')
 rc=job.wait()
v.update(returncode=rc,finished_at=now(),elapsed_seconds=time.monotonic()-start,sampled_scope_peak_bytes=peak)
log=(p/'cpu.stdout').read_text()+(p/'cpu.stderr').read_text()
a=re.search(r'median of 1 runs:\s+(\d+) prompt tokens, (\d+) generated; ([\d.]+) s wall -- ([\d.]+) s evaluating the prompt.*?and ([\d.]+) s generating.*?output ([0-9a-f]+), proposed (\d+) accepted (\d+)',log);rates=re.findall(r'\(([\d.]+) t/s\)',log)
if a and len(rates)==2:
 v.update(prompt_tokens=int(a[1]),generated_tokens=int(a[2]),prefill_tok_s=float(rates[0]),decode_tok_s=float(rates[1]),prefill_seconds=float(a[4]),decode_seconds=float(a[5]),output_digest=a[6],proposed=int(a[7]),accepted=int(a[8]))
 v['output_matches_control']=all(v[k]==base[k]for k in ['prompt_tokens','generated_tokens','output_digest'])
 v['proposal_counts_match_control']=all(v[k]==base[k]for k in ['proposed','accepted'])
 v['observed_decode_change_percent']=100*(v['decode_tok_s']/base['decode_tok_s']-1)
 v['observed_prefill_change_percent']=100*(v['prefill_tok_s']/base['prefill_tok_s']-1)
 timing=(p/'cpu.time').read_text()
 for key,label,mult in [('peak_process_rss_bytes','Maximum resident set size (kbytes)',1024),('major_faults','Major (requiring I/O) page faults',1),('file_system_inputs','File system inputs',1)]:
  m=re.search(re.escape(label)+r':\s*(\d+)',timing)
  if m:v[key]=int(m[1])*mult
 v['phase_seconds_prefill_and_decode']={m[1]:float(m[2])for m in re.finditer(r'^\s+(NORMALIZING|PROJECTING|ATTENDING|FEEDING|JOINING|READING_OUT)\s+([\d.]+) s',log,re.MULTILINE)}
 v['status']='passed'if rc==0 and v['output_matches_control']else'failed'
else:v['status']='failed'
save(p/'evidence.json',v);print(json.dumps(v,indent=2),flush=True)
assert v['status']=='passed','Inspect retained benchmark logs; no automatic rerun.'
