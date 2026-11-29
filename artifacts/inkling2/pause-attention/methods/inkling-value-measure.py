from pathlib import Path
import subprocess,json,hashlib,os,re,sys
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-pause-attention';binary=o/'candidate/tests';sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();tile=sys.argv[1];label='value-tile-'+tile
prompt=o/'attention-8k-prompt.txt';prompt.write_text('a'*8191)
args=[str(binary),'speed','--model',str(o/'attention-d128-32k.gguf'),'--prompt-file',str(prompt),'--max-tokens','128','--threads','1','--batch-size','128','--arith','int8','--kv-cache','q4t','--backend','cpu','--context-size','9216','--repeats','1','--no-cache','--memory-limit','24G','--no-bos','--repeat-penalty','1','--repack','none','--wait','5','--budget','--draft-tokens','0','--ignore-eos']
cmd=['systemd-run','--user','--scope','--quiet','--unit','inkling-'+label,'-p','MemoryMax=20G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(o/(label+'.time'))]+args
v={'status':'running','command':cmd,'binary_sha256':sha(binary),'query_tile':8,'value_tile':int(tile),'protocol':'One measured pass per configuration, no warmup rerun, no concurrent build or test. Synthetic D128 Q8_0 weights, 8K prefix, Q4T; operator diagnostic, not full-model throughput.'};p=o/(label+'.json');p.write_text(json.dumps(v,indent=2)+'\n');print(label,flush=True)
with(o/(label+'.stdout')).open('wb')as out,(o/(label+'.stderr')).open('wb')as err:z=subprocess.run(cmd,cwd=r,env=dict(os.environ,MODEL_RUNNER_INKLING_QUERY_TILE='8',MODEL_RUNNER_INKLING_VALUE_TILE=tile),stdout=out,stderr=err)
t=(o/(label+'.stderr')).read_text();v.update(returncode=z.returncode,status='passed'if z.returncode==0 else'failed')
for g in re.finditer(r'median of 1 runs:\s+(\d+) prompt tokens, (\d+) generated;.*?\(([0-9.]+) t/s\).*?\(([0-9.]+) t/s\).*?output ([0-9a-f]+)',t):v.update(prompt_tokens=int(g[1]),generated_tokens=int(g[2]),prefill_tok_s=float(g[3]),decode_tok_s=float(g[4]),digest=g[5])
v['attending_seconds']=[float(x)for x in re.findall(r'ATTENDING\s+([0-9.]+) s',t)];p.write_text(json.dumps(v,indent=2)+'\n');assert z.returncode==0 and'digest'in v,t[-3000:];print(json.dumps(v),flush=True)
