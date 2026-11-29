from pathlib import Path
import json,subprocess,hashlib,os,re
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/dspark-probe-restored/qualification-retained';o.mkdir(exist_ok=True)
base=json.loads((r/'artifacts/inkling2/obj/gsq-four-next/production-qualification/evidence.json').read_text())
extra=["the platform layer : an open device has a stable identity and its reported capabilities","the agent loop, held to a script","the project state : a working agent's children are made, run and answered for by the harness","the project state : the session's model on /work has each round's call set by what led to it","the project state : /work typed in a session runs the task by identifier or by title","the project state : a project's inference policy sets each call /work and its helpers make, and keeps it"]
prior=json.loads((o/'evidence.json').read_text())if(o/'evidence.json').exists()else{}
binary=hashlib.sha256((r/'tests/bin/tests').read_bytes()).hexdigest()
previous={c['filter']:c for c in prior.get('cases',[])if c['returncode']==0 and c['count']>0}if prior.get('binary_sha256')==binary else{}
e={'status':'running','binary_sha256':hashlib.sha256((r/'tests/bin/tests').read_bytes()).hexdigest(),'cases':[]}
for i,c in enumerate(base['cases']+[{'filter':f}for f in extra]):
 p=o/f'{i:02}.log';f=c['filter']
 if f in previous and p.exists():
  e['cases'].append(previous[f]|{'reused_same_binary_log':True});(o/'evidence.json').write_text(json.dumps(e,indent=2)+'\n');continue
 with p.open('wb')as out:z=subprocess.run([str(r/'tests/bin/tests'),'test','--only',f,'--timed'],cwd=r/'tests',env=dict(os.environ,MODEL_RUNNER_INKLING_REFERENCE_GPU='1',MODEL_RUNNER_INKLING_VALUE_TILE='8'),stdout=out,stderr=subprocess.STDOUT,timeout=300)
 t=p.read_text();m=re.search(r'Total Tests Run:\s+(\d+)',t);e['cases'].append({'filter':f,'count':int(m[1])if m else 0,'returncode':z.returncode,'log':str(p.relative_to(r))});(o/'evidence.json').write_text(json.dumps(e,indent=2)+'\n');print(f,z.returncode,flush=True)
 if z.returncode or not m or int(m[1])==0:e['status']='failed';(o/'evidence.json').write_text(json.dumps(e,indent=2)+'\n');raise RuntimeError(t[-3500:])
e['status']='passed';e['total']=sum(c['count']for c in e['cases']);(o/'evidence.json').write_text(json.dumps(e,indent=2)+'\n');print('Passed',e['total'],'focused cases.',flush=True)
