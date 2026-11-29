from pathlib import Path
import subprocess,os,json,hashlib,shutil
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-resident';env=dict(os.environ,MODEL_RUNNER_PGO='off',MODEL_RUNNER_INKLING_REFERENCE_GPU='1');v={'status':'running','stages':[]}
def run(name,args,cwd=r):
 print(name,flush=True);v['stage']=name;(o/'grid-build-state.json').write_text(json.dumps(v,indent=2)+'\n')
 with(o/(name+'.log')).open('wb')as f:z=subprocess.run(args,cwd=cwd,env=env,stdout=f,stderr=subprocess.STDOUT)
 v['stages'].append({'name':name,'returncode':z.returncode});assert z.returncode==0,(name,(o/(name+'.log')).read_text()[-5000:])
try:
 run('grid-word-equivalence',['python3','/tmp/inkling-vulkan-grid-equivalence.py'])
 run('grid-shader-generation',['python3','/tmp/inkling-vulkan-grid-shaders.py'])
 run('grid-tests-build',['alr','build','--release'],r/'tests')
 for name,which in [('grid-fixtures','native Vulkan GSQ products match independent reference'),('grid-experts','native Vulkan GSQ fused experts preserve reference activation'),('grid-residency','optional native Vulkan resident integer mixture')]:
  run(name,[str(r/'tests/bin/tests'),'test','--only','native Inkling : '+which,'--timed'],r/'tests')
 d=o/'candidate-grid';d.mkdir(exist_ok=True);sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
 old=json.loads((o/'before/source-sha256.json').read_text());(d/'source-sha256.json').write_text(json.dumps({n:sha(r/n)for n in old},indent=2)+'\n')
 for n in ['bin/model_runner','tests/bin/tests']:
  p=d/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p)
 (d/'binary-sha256.json').write_text(json.dumps({n:sha(d/n)for n in ['bin/model_runner','tests/bin/tests']},indent=2)+'\n')
 v['status']='passed';print('Grid shader and resident routing qualified; candidate frozen.',flush=True)
except BaseException as e:
 v.update(status='failed',error=str(e));raise
finally:(o/'grid-build-state.json').write_text(json.dumps(v,indent=2)+'\n')
