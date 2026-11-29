from pathlib import Path
import subprocess,json,hashlib,os,datetime,shutil,tarfile,re,sys
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan/compact';o.mkdir(exist_ok=True)
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
now=lambda:datetime.datetime.now(datetime.timezone.utc).isoformat()
v={'status':'running','started_at':now()};save(o/'flow.json',v)
profiles=o/'pgo-data';profiles.mkdir(exist_ok=True)
base=json.load(open(r/'docs/inkling2-gsq-selected-evidence.json'));original=Path(base['pgo']['directory']) if 'directory' in base['pgo'] else None
manifest=json.load(open(r/base['pgo']['profile_manifest']))
old=r/'artifacts/inkling2/obj/gsq-profiled-next/pgo-data'
for n,h in manifest.items():
 if 'model_runner-backend-cpu.gcda' in n:
  assert sha(old/n)==h
  p=profiles/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(old/n,p)
buildenv={'MODEL_RUNNER_PGO':'use','MODEL_RUNNER_PGO_UNITS':'decoder','MODEL_RUNNER_PGO_DIR':str(profiles)};save(o/'build-environment.json',buildenv)
qscript=Path('/tmp/inkling-ngram-qualify.py').read_text().replace("o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan/ngram-qualification';o.mkdir(exist_ok=True)","o=Path(os.environ['INKLING_QUAL_DIR']);o.mkdir(exist_ok=True)")
Path('/tmp/inkling-compact-qualify.py').write_text(qscript)
def run(stage,args,cwd=r,final=False):
 v.update(stage=stage,stage_started_at=now());save(o/'flow.json',v);print(stage,flush=True)
 env=dict(os.environ,MODEL_RUNNER_PGO='off',MODEL_RUNNER_INKLING_REFERENCE_GPU='1',INKLING_QUAL_DIR=str(o/stage))
 if final:env.update(buildenv)
 with (o/(stage+'.log')).open('wb') as f:z=subprocess.run(args,cwd=cwd,env=env,stdout=f,stderr=subprocess.STDOUT)
 assert z.returncode==0,(stage,(o/(stage+'.log')).read_text()[-5000:])
try:
 if '--resume' not in sys.argv:run('training-compile',['alr','exec','--','gprbuild','-Pmodel_runner.gpr','-c','-u','-s','model_runner-llama.adb','-cargs:Ada','-fprofile-generate='+str(profiles),'-fprofile-update=atomic'])
 obj=sha(r/'obj/release/model_runner-llama.o')
 run('training-tests-build',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-largs','-fprofile-generate='+str(profiles)],r/'tests');assert sha(r/'obj/release/model_runner-llama.o')==obj
 run('training-qualification',['python3','/tmp/inkling-compact-qualify.py'])
 turns=o/'training-turns';turns.mkdir(exist_ok=True);(turns/'01.txt').write_text(' '.join(['Hello']*128))
 args=json.load(open(r/'artifacts/inkling2/obj/gsq-layout-mix-pack/01-layout/training/training.json'))['command'];args=args[args.index('speed')-1:];args[0]=str(r/'tests/bin/tests')
 args[args.index('--prompt-file')+1]=str(turns/'01.txt');args[args.index('--turns')+1]=str(turns)
 run('training-turn',['systemd-run','--user','--scope','--quiet','--unit','inkling-compact-training','-p','MemoryMax=20G','-p','MemorySwapMax=0']+args)
 log=(o/'training-turn.log').read_text();assert '4f1d96c1112e7b25' in log
 pins={str(p.relative_to(profiles)):sha(p)for p in profiles.rglob('*.gcda')};assert len(pins)==2
 for n,h in manifest.items():
  if 'model_runner-backend-cpu.gcda' in n:assert pins[n]==h
 save(o/'profile-sha256.json',pins)
 with tarfile.open(o/'profiles.tar.gz','w:gz')as a:
  for n in pins:a.add(profiles/n,arcname=n)
 run('final-build',['alr','exec','--','gprbuild','-Pmodel_runner.gpr','-j8','-p','-s'],final=True)
 run('final-tests',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-s'],r/'tests',True)
 run('final-probe',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-s','no_adapter_probe.adb'],r/'tests',True)
 run('final-qualification',['python3','/tmp/inkling-compact-qualify.py'],final=True)
 v.update(status='passed',finished_at=now());save(o/'flow.json',v);print('Compact candidate built and qualified.',flush=True)
except BaseException as e:
 v.update(status='failed',finished_at=now(),error=str(e));save(o/'flow.json',v);raise
