from pathlib import Path
import json,subprocess,hashlib,os,re
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-unroll-opt/qualification';o.mkdir(exist_ok=True)
old=json.loads((r/'artifacts/inkling2/obj/gsq-four-next/production-qualification/evidence.json').read_text());e={'status':'running','binary_sha256':hashlib.sha256((r/'tests/bin/tests').read_bytes()).hexdigest(),'cases':[]}
for i,c in enumerate(old['cases']+[{'filter':'the platform layer : an open device has a stable identity and its reported capabilities'}]):
 p=o/f'{i:02}.log';f=c['filter']
 with p.open('wb')as out:z=subprocess.run([str(r/'tests/bin/tests'),'test','--only',f,'--timed'],cwd=r/'tests',env=dict(os.environ,MODEL_RUNNER_INKLING_REFERENCE_GPU='1',MODEL_RUNNER_INKLING_VALUE_TILE='8'),stdout=out,stderr=subprocess.STDOUT,timeout=300)
 t=p.read_text();m=re.search(r'Total Tests Run:\s+(\d+)',t);e['cases'].append({'filter':f,'count':int(m[1])if m else 0,'returncode':z.returncode,'log':str(p.relative_to(r))});(o/'evidence.json').write_text(json.dumps(e,indent=2)+'\n');print(f,z.returncode,flush=True)
 if z.returncode or not m or int(m[1])==0:e['status']='failed';(o/'evidence.json').write_text(json.dumps(e,indent=2)+'\n');raise RuntimeError(t[-3500:])
e['status']='passed';e['total']=sum(c['count']for c in e['cases']);(o/'evidence.json').write_text(json.dumps(e,indent=2)+'\n');print('Passed',e['total'],'focused cases.',flush=True)
