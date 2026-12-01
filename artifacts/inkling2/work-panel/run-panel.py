# Graded Inkling /work panel: one case, one attempt, independent grade.
# python3 -I run-panel.py CASE LABEL BINARY [OPTIONS]   (BINARY needs ../resources beside its bin/)
# OPTIONS replaces the drafting choice, e.g. '--draft-tokens 3 --draft-model PATH'; default no drafting.
# OPTIONS 'defaults [...]' also drops the panel's --max-tokens 256 and low effort.
# OPTIONS 'own-context' drops --context-size 8192: the context /work takes unasked.
# PANEL_BACKEND=device runs on the GPU (default cpu); PANEL_KV= sets the cache (default q4t, empty for the model's own).
# PANEL_MODEL=PATH grades another Inkling-architecture file (default the IQ3_S Inkling).
# Cases: short-edit tool-heavy resumed-edit find styled convention
#        times-negative subtract described. Results: artifacts/inkling2/obj/work-panel.
# The run's own default batch size, as /work uses it (the earlier drivers pinned 128).
from pathlib import Path
import json,subprocess,os,sys,time,re,shutil,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/work-panel';case,mode,binary=sys.argv[1:4];extra=sys.argv[4].split()if len(sys.argv)>4 else[]
assert re.fullmatch(r'[a-z0-9-]+',mode),'label: lower case, digits, dashes'
a=o/'attempts'/f'{case}-{mode}';a.mkdir(parents=True,exist_ok=True);active=Path('/tmp/model-runner-inkling-work-panel/active')
assert not(a/'result.json').exists(),'An attempt already exists; do not repeat a measured case.'
assert not active.exists()or not list(active.iterdir()),'Previous actor artifacts must be archived first.'
for ancestor in active.parents:
 assert not(ancestor/'.model_runner').exists(),f'Actor path inherits a project: {ancestor}'
task={'short-edit':'edit','tool-heavy':'delegate-edit','resumed-edit':'edit'}.get(case,case);frozen=r;budget=900
common=['--backend',os.environ.get('PANEL_BACKEND','cpu'),'--threads','8']+(['--kv-cache',os.environ.get('PANEL_KV','q4t')]if os.environ.get('PANEL_KV','q4t')else[])+['--expert-cache','0','--memory-limit','24G','--no-paged','--mmap','--temperature','0','--repeat-penalty','1','--seed','42','--max-tokens','256','--max-parallel','1','--color','never','--reasoning-effort','low']
# OPTIONS may begin with 'defaults': the reply limit and effort /work takes unasked (no --max-tokens 256, no low effort).
own='own-context'in extra;extra=[x for x in extra if x!='own-context']
if extra[:1]==['defaults']:
 extra=extra[1:];common=[x for i,x in enumerate(common)if x not in('--max-tokens','--reasoning-effort')and(i==0 or common[i-1]not in('--max-tokens','--reasoning-effort'))]
variant=extra or['--draft-tokens','0']
args=[str(frozen/'tests/bin/tests'),'agent-trial','--model',os.environ.get('PANEL_MODEL','/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf'),'--program',binary,'--task',task,'--options',' '.join(common+variant),'--repeats','1','--max-seconds',str(budget),'--context-size','8192','--inference','fixed','--knowledge','off','--out',str(active)]
if own:i=args.index('--context-size');del args[i:i+2]
if case=='resumed-edit':args+=['--resume-work','on']
unit=f'inkling-workpanel-{case}-{mode}'
cmd=['systemd-run','--user','--scope','--quiet','--unit',unit,'-p','MemoryMax=22G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(a/'time.txt')]+args
save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
e={'status':'running','case':case,'mode':mode,'task':task,'command':cmd,'started_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'work_budget_seconds_per_invocation':budget,'context':8192,'scope_memory_bytes':22*2**30,'scope_swap_bytes':0,'one_attempt':True}
save(a/'running.json',e);save(o/'current.json',e)
started=time.monotonic();cg=None;peak=0
with(a/'stdout.log').open('wb')as out,(a/'stderr.log').open('wb')as err:
 p=subprocess.Popen(cmd,cwd=r/'tests',env=dict(os.environ,MODEL_RUNNER_REPORT_SETTINGS='1'),stdout=out,stderr=err)
 while p.poll()is None:
  time.sleep(5)
  if cg is None:
   z=subprocess.run(['systemctl','--user','show',unit+'.scope','--property=ControlGroup','--value'],capture_output=True,text=True)
   if z.returncode==0 and z.stdout.strip():cg=Path('/sys/fs/cgroup')/z.stdout.strip().lstrip('/')
  if cg is not None:
   try:peak=max(peak,int((cg/'memory.peak').read_text()))
   except(OSError,ValueError):pass
  if time.monotonic()-started>(3000 if case=='resumed-edit'else 2100):
   subprocess.run(['systemctl','--user','kill','--signal=TERM',unit+'.scope'],capture_output=True);e['outer_timeout']=True;break
 rc=p.wait(timeout=30)
e.update(returncode=rc,elapsed_seconds=time.monotonic()-started,finished_at=datetime.datetime.now(datetime.timezone.utc).isoformat(),sampled_scope_peak_bytes=peak)
stdout=(a/'stdout.log').read_text(errors='replace');timing=(a/'time.txt').read_text(errors='replace')if(a/'time.txt').exists()else''
root=list(active.glob('trial-*/.trial-session.txt'))
text=root[0].read_text(errors='replace')if len(root)==1 else'\n'.join(p.read_text(errors='replace')for p in active.glob('*-live.txt'))
# Strip terminal styling for diagnostics; the original byte stream is retained.
text=re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]','',text).replace('\r','')
def frames(marker):
 records=[]
 for m in re.finditer(re.escape(marker)+' ',text):
  try:v,_=json.JSONDecoder().raw_decode(text[m.end():]);records.append(v)
  except json.JSONDecodeError:pass
 return records
gen=frames('MODEL_RUNNER_GENERATION_METRICS');agents=frames('MODEL_RUNNER_AGENT_METRICS');roles={v['session']:v['role']for v in agents};save(a/'generation-metrics.json',gen);save(a/'agent-metrics.json',agents);save(a/'settings.json',frames('MODEL_RUNNER_SETTINGS'))
read=sum(v['prompt_tokens']-v['reused_tokens']for v in gen if not(v['reason']=='runtime_error'and v['prefill_ns']==0));reused=sum(v['reused_tokens']for v in gen);tokens=sum(v['generated_tokens']for v in gen);pre=sum(v['prefill_ns']for v in gen);dec=sum(v['decode_ns']for v in gen)
e.update(generation_calls=len(gen),tool_calls=sum(v['calls']for v in agents),prompt_read_tokens=read,prompt_reused_tokens=reused,generated_tokens=tokens,drafted_tokens=sum(v['drafted_tokens']for v in gen),accepted_drafts=sum(v['accepted_drafts']for v in gen),prefill_seconds=pre/1e9,decode_seconds=dec/1e9,prefill_tok_s=read*1e9/pre if pre else None,decode_tok_s=tokens*1e9/dec if dec else None,root_generations=sum(roles.get(v['session'])=='root'for v in gen),helper_generations=sum(roles.get(v['session'])=='helper'for v in gen),unattributed_generations=sum(v['session']not in roles for v in gen),interrupt_announced='agent-trial: interrupting at first tool'in stdout,resume_announced='agent-trial: resuming durable task'in stdout)
m=re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',timing);e['peak_process_rss_bytes']=int(m[1])*1024 if m else None
m=re.search(r'independent grade:\s+(\w+)',stdout);e['independent_grade']=m[1]if m else None
e['verified']=rc==0 and e['independent_grade']=='PASSED'
if case=='resumed-edit':e['verified']=e['verified']and e['interrupt_announced']and e['resume_announced']
e['status']='passed'if e['verified']else'failed'


if active.exists():shutil.move(str(active),str(a/'projects'))
save(a/'result.json',e);save(o/'current.json',e);print(json.dumps({k:e[k]for k in ['case','mode','status','independent_grade','elapsed_seconds','tool_calls','generated_tokens','prompt_read_tokens','prompt_reused_tokens','drafted_tokens','accepted_drafts','prefill_tok_s','decode_tok_s','peak_process_rss_bytes']}),flush=True)
