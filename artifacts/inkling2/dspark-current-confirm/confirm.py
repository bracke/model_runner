from pathlib import Path
import json,hashlib,subprocess,re,os,time,datetime,shutil
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/dspark-current-confirm';o.mkdir(exist_ok=False)
read=lambda p:json.loads(p.read_text());sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n');now=lambda:datetime.datetime.now(datetime.timezone.utc).isoformat()
s=read(r/'docs/inkling2-gsq-selected-evidence.json');base=s['latest_baseline_confirmation'];build=s['current_native_build']
save(o/'previous-selection.json',s)
source=read(r/build['source_manifest']);assert all(sha(r/p)==v for p,v in source.items())
binaries=read(r/build['binary_manifest']);assert all(sha(r/p)==v for p,v in binaries.items())
exe=r/'artifacts/inkling2/obj/iq3-fused-down/candidate/tests/bin/tests';assert sha(exe)==binaries['tests/bin/tests']
args=base['command'][base['command'].index('speed'):]
assert args[args.index('--draft-tokens')+1]=='7'and args[args.index('--max-tokens')+1]=='512'
prompt=Path(args[args.index('--prompt-file')+1]);draft=Path(args[args.index('--draft-model')+1])
shutil.copy2(prompt,o/'prompt-2048.txt')
save(o/'source-sha256.json',source);save(o/'binary-sha256.json',binaries)
unit='inkling-dspark-v36-confirm'
cmd=['systemd-run','--user','--scope','--quiet','--unit',unit,'-p','MemoryMax=20G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(o/'cpu.time'),str(exe)]+args
v={'schema':'model_runner.inkling2_dspark_current_confirm.v1','status':'running','started_at':now(),'command':cmd,'binary_sha256':binaries['tests/bin/tests'],'source_manifest':build['source_manifest'],'binary_manifest':build['binary_manifest'],'qualification':build['full_qualification'],'qualified_cases':build['qualified_cases'],'source_inputs_verified':len(source),'baseline':base,'checkpoint':s['checkpoint'],'draft_checkpoint':{'path':str(draft),'bytes':draft.stat().st_size,'sha256':sha(draft)},'prompt':{'path':str(prompt),'bytes':prompt.stat().st_size,'sha256':sha(prompt)},'runtime_environment':{k:os.environ.get(k)for k in ['MODEL_RUNNER_INKLING_QUERY_TILE','MODEL_RUNNER_INKLING_VALUE_TILE','MODEL_RUNNER_INKLING_INTEGER_WIDTH']},'protocol':'Historical 2048/512 native CPU IQ3_S/int8/Q4T protocol, eight workers, batch128, context2688, no repack or prefix caching, seven DSpark proposals; one warmup plus one measured pass. Same CLI options, prompt and 20GiB/swap0 scope; current source and native defaults. No concurrent build, test or other model job.'}
save(o/'evidence.json',v);print('Starting historical DSpark protocol on current build.',flush=True)
start=time.monotonic();peak=0;cg=None
with(o/'cpu.stdout').open('wb')as stdout,(o/'cpu.stderr').open('wb')as stderr:
 p=subprocess.Popen(cmd,cwd=r,stdout=stdout,stderr=stderr)
 while p.poll()is None:
  time.sleep(5)
  if cg is None:
   z=subprocess.run(['systemctl','--user','show',unit+'.scope','--property=ControlGroup','--value'],capture_output=True,text=True)
   if z.returncode==0 and z.stdout.strip():cg=Path('/sys/fs/cgroup')/z.stdout.strip().lstrip('/')
  if cg is not None:
   try:peak=max(peak,int((cg/'memory.peak').read_text()))
   except(OSError,ValueError):pass
  if time.monotonic()-start>1500:
   subprocess.run(['systemctl','--user','kill','--signal=TERM',unit+'.scope'],capture_output=True)
   raise RuntimeError('Benchmark exceeded timeout; retained logs. No automatic retry.')
 rc=p.wait()
v.update(returncode=rc,finished_at=now(),elapsed_seconds=time.monotonic()-start,sampled_scope_peak_bytes=peak)
log=(o/'cpu.stdout').read_text()+(o/'cpu.stderr').read_text()
a=re.search(r'median of 1 runs:\s+(\d+) prompt tokens, (\d+) generated; ([\d.]+) s wall -- ([\d.]+) s evaluating the prompt.*?and ([\d.]+) s generating.*?output ([0-9a-f]+), proposed (\d+) accepted (\d+)',log)
rates=re.findall(r'\(([\d.]+) t/s\)',log)
if a and len(rates)==2:
 v.update(prompt_tokens=int(a[1]),generated_tokens=int(a[2]),prefill_tok_s=float(rates[0]),decode_tok_s=float(rates[1]),prefill_seconds=float(a[4]),decode_seconds=float(a[5]),output_digest=a[6],proposed=int(a[7]),accepted=int(a[8]))
 v['output_and_acceptance_match']=all(v[k]==base[k]for k in ['prompt_tokens','generated_tokens','output_digest','proposed','accepted'])
 v['observed_decode_change_percent']=100*(v['decode_tok_s']/base['decode_tok_s']-1)
 v['observed_prefill_change_percent']=100*(v['prefill_tok_s']/base['prefill_tok_s']-1)
 timing=(o/'cpu.time').read_text()
 for key,label,mult in [('peak_process_rss_bytes','Maximum resident set size (kbytes)',1024),('major_faults','Major (requiring I/O) page faults',1),('file_system_inputs','File system inputs',1)]:
  m=re.search(re.escape(label)+r':\s*(\d+)',timing)
  if m:v[key]=int(m[1])*mult
 v['phase_seconds_prefill_and_decode']={m[1]:float(m[2])for m in re.finditer(r'^\s+(NORMALIZING|PROJECTING|ATTENDING|FEEDING|JOINING|READING_OUT)\s+([\d.]+) s',log,re.MULTILINE)}
 v['status']='passed'if rc==0 and v['output_and_acceptance_match']else'failed'
else:v['status']='failed'
save(o/'evidence.json',v)
print(json.dumps({k:v[k]for k in ['status','returncode','prefill_tok_s','decode_tok_s','output_and_acceptance_match','elapsed_seconds']if k in v},indent=2),flush=True)
if v['status']!='passed':raise RuntimeError('Inspect saved run: missing metrics or baseline output/acceptance mismatch.')
