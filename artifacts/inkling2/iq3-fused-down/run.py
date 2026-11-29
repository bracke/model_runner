from pathlib import Path
import subprocess, json, os, time, datetime, re
r=Path('/home/bent/Projekte/Ada/model_runner')
o=r/'artifacts/inkling2/obj/iq3-fused-down'
save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
shared=['speed','--model','/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf',
 '--backend','cpu','--threads','8','--batch-size','128','--arith','int8','--kv-cache','q4t',
 '--repack','none','--draft-tokens','0','--memory-limit','24G','--context-size','4352',
 '--max-tokens','64','--repeat-penalty','1','--ignore-eos','--no-bos','--no-cache','--no-paged',
 '--full-turns','--turns',str(o/'turns'),'--budget','--wait','5']
protocol={'status':'running','arms':['control','candidate'],'native_settings':shared,
 'method':'Sequential weight-file read outside timing before each fresh full-prompt arm, control then candidate; one measured session per arm, no inference warmup or automatic rerun.',
 'scope_memory_bytes':22*2**30,'scope_swap_bytes':0,'other_model_or_build_jobs':False}
save(o/'protocol.json',protocol)
for arm in protocol['arms']:
 p=o/'measurement'/arm;p.mkdir(parents=True,exist_ok=True)
 assert not(p/'result.json').exists(),'Do not repeat a measured arm.'
 warm_start=time.monotonic()
 with Path(shared[2]).open('rb') as weights:
  while weights.read(16*1024*1024):pass
 save(p/'file-cache-warm.json',{'method':'Sequential 16 MiB reads; no hashing, inference, or global cache reset.','bytes':Path(shared[2]).stat().st_size,'seconds':time.monotonic()-warm_start})
 unit=f'inkling-iq3-fused-down-{arm}'
 cmd=['systemd-run','--user','--scope','--quiet','--unit',unit,'-p','MemoryMax=22G','-p','MemorySwapMax=0',
 '/usr/bin/time','-v','-o',str(p/'time.txt'),str(o/arm/'tests/bin/tests')]+shared
 info={'status':'running','arm':arm,'command':cmd,'started_at':datetime.datetime.now(datetime.timezone.utc).isoformat()}
 save(p/'running.json',info);save(o/'current.json',info)
 start=time.monotonic();peak=0;cg=None
 with(p/'stdout.log').open('wb')as stdout,(p/'stderr.log').open('wb')as stderr:
  process=subprocess.Popen(cmd,cwd=r/'tests',stdout=stdout,stderr=stderr,
    env=dict(os.environ,MODEL_RUNNER_INKLING_QUERY_TILE='8',MODEL_RUNNER_INKLING_VALUE_TILE='8'))
  while process.poll()is None:
   time.sleep(5)
   if cg is None:
    z=subprocess.run(['systemctl','--user','show',unit+'.scope','--property=ControlGroup','--value'],capture_output=True,text=True)
    if z.returncode==0 and z.stdout.strip():cg=Path('/sys/fs/cgroup')/z.stdout.strip().lstrip('/')
   if cg is not None:
    try:peak=max(peak,int((cg/'memory.peak').read_text()))
    except(OSError,ValueError):pass
   if time.monotonic()-start>1800:
    subprocess.run(['systemctl','--user','kill','--signal=TERM',unit+'.scope'],capture_output=True)
    raise RuntimeError('Measurement timeout; do not retry automatically.')
  rc=process.wait()
 text=(p/'stderr.log').read_text(errors='replace')
 line=next((v for v in text.splitlines()if'comparison result:'in v),'')
 fields=dict(re.findall(r'(\w+)=\s*(\S+)',line))
 result=info|{'returncode':rc,'elapsed_seconds':time.monotonic()-start,'sampled_scope_peak_bytes':peak,
  'finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'comparison':fields}
 m=re.search(r'turn\s+1:\s+(\d+) new prompt tokens of\s+(\d+).*?,\s+(\d+) generated',text)
 if m:result.update(prompt_tokens=int(m[1]),prompt_total=int(m[2]),generated_tokens=int(m[3]))
 m=re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',(p/'time.txt').read_text())
 if m:result['peak_process_rss_bytes']=int(m[1])*1024
 result['status']='passed'if rc==0 and fields and result.get('prompt_tokens')==4096 and result.get('generated_tokens')==64 else'failed'
 save(p/'result.json',result);save(o/'current.json',result)
 print(json.dumps(result),flush=True)
 if result['status']!='passed':raise RuntimeError('Invalid measured arm; inspect retained logs.')
protocol['status']='complete';save(o/'protocol.json',protocol)
