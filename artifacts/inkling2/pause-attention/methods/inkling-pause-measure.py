from pathlib import Path
import subprocess,json,hashlib,os,re,sys,time
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-pause-attention';sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
label=sys.argv[1];binary=Path(sys.argv[2]);prompt=r/'artifacts/inkling2/obj/gsq-four-next/corpus/edit-4096.txt';turns=o/'repeat-dspark';turns.mkdir(exist_ok=True)
for i in range(4):(turns/f'{i+1:02}.txt').write_bytes(prompt.read_bytes())
args=[str(binary),'speed','--model','/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf','--prompt-file',str(prompt),'--max-tokens','64','--threads','8','--batch-size','128','--arith','int8','--kv-cache','q4t','--backend','cpu','--context-size','4608','--repeats','1','--no-cache','--memory-limit','24G','--no-bos','--repeat-penalty','1','--repack','none','--wait','5','--budget','--draft-model','/home/bent/models/Inkling-2-Mini-dspark-Q8_0.gguf','--draft-tokens','7','--compare-drafts','--turns',str(turns),'--repeat-draft-mode','1']
cmd=['systemd-run','--user','--scope','--quiet','--unit','inkling-pause-'+label,'-p','MemoryMax=20G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(o/(label+'.time'))]+args
v={'status':'running','command':cmd,'binary_sha256':sha(binary),'weights':'GSQ-RCO IQ3_S','cache':'Q4T','loops':3,'pgo':'off for both controlled builds','prompt_sha256':sha(prompt),'protocol':'One measured invocation per configuration; same 4K prompt, prime/plain/first DSpark/repeated DSpark; no concurrent build or test.'}
p=o/(label+'.json');p.write_text(json.dumps(v,indent=2)+'\n');print(label,flush=True)
with(o/(label+'.stdout')).open('wb')as out,(o/(label+'.stderr')).open('wb')as err:z=subprocess.run(cmd,cwd=r,env=dict(os.environ,MODEL_RUNNER_INKLING_QUERY_TILE='8',MODEL_RUNNER_INKLING_VALUE_TILE='1'),stdout=out,stderr=err)
t=(o/(label+'.stderr')).read_text();v.update(returncode=z.returncode,status='passed'if z.returncode==0 else'failed');v['rows']=[]
for g in re.finditer(r'comparison result: mode=\s*(\d+) prefill_tok_s=([0-9.]+) decode_tok_s=([0-9.]+) first_text_ms=([0-9.]+) digest=([0-9a-f]+) proposed=\s*(\d+) accepted=\s*(\d+) cache=([A-Z_]+)(?: policy_reused=(TRUE|FALSE))?',t):
 v['rows'].append(dict(mode=int(g[1]),prefill_tok_s=float(g[2]),decode_tok_s=float(g[3]),first_text_ms=float(g[4]),digest=g[5],proposed=int(g[6]),accepted=int(g[7]),cache=g[8],policy_reused=g[9]=='TRUE'))
p.write_text(json.dumps(v,indent=2)+'\n');assert z.returncode==0 and len(v['rows'])==4,t[-2000:];print(json.dumps(v['rows']),flush=True)
