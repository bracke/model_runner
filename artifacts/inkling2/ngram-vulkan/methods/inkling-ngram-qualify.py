from pathlib import Path
import json,subprocess,hashlib,os,re
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan/ngram-qualification';o.mkdir(exist_ok=True);base=json.load(open(r/'docs/inkling2-gsq-selected-evidence.json'));filters=[x['filter'] for x in base['validation']['cases']]+['llama inference : hashed ngram','llama inference : long hashed ngram','llama inference : the lookup proposes','llama inference : a run drafting from its own context','command line and generation : each malformed command line','command line and generation : every option reaches','command line and generation : the help screen']
e={'status':'running','binary_sha256':hashlib.sha256((r/'tests/bin/tests').read_bytes()).hexdigest(),'cases':[]}
for i,f in enumerate(filters):
 p=o/f'{i:02}.log'
 with p.open('wb') as out:z=subprocess.run([str(r/'tests/bin/tests'),'test','--only',f,'--timed'],cwd=r/'tests',env=dict(os.environ,MODEL_RUNNER_INKLING_REFERENCE_GPU='1'),stdout=out,stderr=subprocess.STDOUT,timeout=300)
 t=p.read_text();m=re.search(r'Total Tests Run:\s+(\d+)',t);e['cases'].append({'filter':f,'count':int(m[1]) if m else 0,'returncode':z.returncode,'log':str(p.relative_to(r))});(o/'evidence.json').write_text(json.dumps(e,indent=2)+'\n');print(f,z.returncode,flush=True);assert z.returncode==0 and m and int(m[1])>0,t[-4000:]
e['status']='passed';(o/'evidence.json').write_text(json.dumps(e,indent=2)+'\n');print('Passed',sum(c['count'] for c in e['cases']),'focused cases.',flush=True)
