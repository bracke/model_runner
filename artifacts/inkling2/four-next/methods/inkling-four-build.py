from pathlib import Path
import subprocess,os,json,hashlib,sys
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-four-next';pgo=o/'pgo-data';pgo.mkdir(exist_ok=True);sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();v={'status':'building'}
env=dict(os.environ,MODEL_RUNNER_PGO='off')
def run(name,args,cwd=r):
 v['stage']=name;(o/'build-state.json').write_text(json.dumps(v,indent=2)+'\n');print(name,flush=True)
 with(o/(name+'.log')).open('wb')as f:z=subprocess.run(args,cwd=cwd,env=env,stdout=f,stderr=subprocess.STDOUT)
 assert z.returncode==0,(name,(o/(name+'.log')).read_text()[-5000:])
try:
 if '--resume'not in sys.argv:run('instrument-units',['alr','exec','--','gprbuild','-Pmodel_runner.gpr','-c','-u','-s','model_runner-llama.adb','model_runner-backend-cpu.adb','-cargs:Ada','-fprofile-generate='+str(pgo),'-fprofile-update=atomic'])
 obj={n:sha(r/('obj/release/model_runner-'+n+'.o'))for n in ['llama','backend-cpu']}
 run('instrument-tests',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-largs','-fprofile-generate='+str(pgo)],r/'tests');assert all(sha(r/('obj/release/model_runner-'+n+'.o'))==h for n,h in obj.items())
 env['MODEL_RUNNER_INKLING_REFERENCE_GPU']='1';env['MODEL_RUNNER_INKLING_BENCH_FIXTURE']=str(o/'attention-d128.gguf')
 run('new-regression',['./bin/tests','test','--only','native Inkling : earlier prefix','--timed'],r/'tests')
 v['status']='qualified-new-test';(o/'build-state.json').write_text(json.dumps(v,indent=2)+'\n')
except BaseException as e:
 v.update(status='failed',error=str(e));(o/'build-state.json').write_text(json.dumps(v,indent=2)+'\n');raise
