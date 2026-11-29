from pathlib import Path
import os,subprocess,json,hashlib,tarfile,datetime
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-four-next';pgo=o/'pgo-data';sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n')
env=dict(os.environ,MODEL_RUNNER_PGO='off',MODEL_RUNNER_INKLING_REFERENCE_GPU='1',MODEL_RUNNER_INKLING_BENCH_FIXTURE=str(o/'attention-d128.gguf'),INKLING_QUAL_DIR=str(o/'training-qualification'))
v={'status':'running','started_at':datetime.datetime.now(datetime.timezone.utc).isoformat()}
def run(name,args,cwd=r):
 v['stage']=name;save(o/'training-state.json',v);print(name,flush=True)
 with(o/(name+'.log')).open('wb')as f:z=subprocess.run(args,cwd=cwd,env=env,stdout=f,stderr=subprocess.STDOUT)
 assert z.returncode==0,(name,(o/(name+'.log')).read_text()[-5000:])
try:
 obj={n:sha(r/('obj/release/model_runner-'+n+'.o'))for n in ['llama','backend-cpu']}
 run('training-relink',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-largs','-fprofile-generate='+str(pgo)],r/'tests')
 assert all(sha(r/('obj/release/model_runner-'+n+'.o'))==h for n,h in obj.items())
 run('training-qualification',['python3','/tmp/inkling-compact-qualify.py'])
 q=json.load(open(o/'training-qualification/evidence.json'));assert sum(x['count']for x in q['cases'])==80
 args=[str(r/'tests/bin/tests'),'speed','--model','/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf','--draft-model','/home/bent/models/Inkling-2-Mini-dspark-Q8_0.gguf','--prompt-file',str(o/'corpus/edit-2048.txt'),'--turns',str(o/'training-turns'),'--compare-drafts','--draft-tokens','7','--max-tokens','64','--threads','8','--batch-size','128','--arith','int8','--kv-cache','q4t','--backend','cpu','--context-size','4608','--no-cache','--memory-limit','24G','--no-bos','--repeat-penalty','1','--repack','none','--wait','5','--budget']
 cmd=['systemd-run','--user','--scope','--quiet','--unit','inkling-four-coding-profile','-p','MemoryMax=20G','-p','MemorySwapMax=0']+args
 save(o/'training-command.json',{'command':cmd,'protocol':'One instrumented representative coding pass, not throughput evidence; new decoder AND CPU profiles. Three repository scenarios at2K/4K, all decode modes, plus focused CPU/Vulkan fixtures. No training warmup.'})
 run('coding-training',cmd)
 pins={str(p.relative_to(pgo)):sha(p)for p in pgo.rglob('*.gcda')};assert len(pins)==2;save(o/'profile-sha256.json',pins)
 with tarfile.open(o/'profiles.tar.gz','w:gz')as a:
  for n in pins:a.add(pgo/n,arcname=n)
 env.update(MODEL_RUNNER_PGO='use',MODEL_RUNNER_PGO_UNITS='decoder',MODEL_RUNNER_PGO_DIR=str(pgo));save(o/'build-environment.json',{k:env[k]for k in ['MODEL_RUNNER_PGO','MODEL_RUNNER_PGO_UNITS','MODEL_RUNNER_PGO_DIR']})
 run('production-build',['alr','exec','--','gprbuild','-Pmodel_runner.gpr','-j8','-p','-s'])
 run('production-tests',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-s'],r/'tests')
 run('production-probe',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-s','no_adapter_probe.adb'],r/'tests')
 env['INKLING_QUAL_DIR']=str(o/'production-qualification');run('production-qualification',['python3','/tmp/inkling-compact-qualify.py'])
 for n in ['bin/model_runner','tests/bin/tests','tests/bin/no_adapter_probe']:
  nm=subprocess.check_output(['nm','--defined-only',str(r/n)],text=True);assert not any(x in nm for x in ['__gcov_init','__gcov_exit','__gcov_merge'])
 v['status']='passed';save(o/'training-state.json',v);print('Fresh coding profiles and production build qualified.',flush=True)
except BaseException as e:
 v.update(status='failed',error=str(e));save(o/'training-state.json',v);raise
