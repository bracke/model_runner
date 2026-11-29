from pathlib import Path
import subprocess,json,hashlib,os,re,sys
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-prefix-retry';label=sys.argv[1];binary=Path(sys.argv[2]);policy='policy'in label
turns=(r/'artifacts/inkling2/obj/gsq-four-next/repeat-both')if policy else o/'corpus/plain-prefix-turns';prompt=next(turns.glob('*.txt'))
args=[str(binary),'speed','--model','/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf','--prompt-file',str(prompt),'--max-tokens','64'if policy else'1','--threads','8','--batch-size','128','--arith','int8','--kv-cache','q4t','--backend','cpu','--context-size','4608'if policy else'2304','--repeats','1','--no-cache','--memory-limit','24G','--no-bos','--repeat-penalty','1','--repack','none','--wait','5','--budget','--draft-model','/home/bent/models/Inkling-2-Mini-dspark-Q8_0.gguf','--draft-tokens','7','--compare-drafts','--turns',str(turns)]
if policy:args+=['--repeat-draft-mode','3']
else:
 at=args.index('--draft-model');args=args[:at]+['--draft-tokens','0','--full-turns','--turns',str(turns)]
cmd=['systemd-run','--user','--scope','--quiet','--unit','inkling-prefix-retry-'+label,'-p','MemoryMax=20G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(o/(label+'.time'))]+args
v={'status':'running','command':cmd,'binary_sha256':hashlib.sha256(binary.read_bytes()).hexdigest(),'protocol':'One measured invocation per configuration. Release PGO off; no concurrent build/test/model job. IQ3_S/Q4T, three loops, no repacking.'};p=o/(label+'.json');p.write_text(json.dumps(v,indent=2)+'\n');print(label,flush=True)
with(o/(label+'.stdout')).open('wb')as out,(o/(label+'.stderr')).open('wb')as err:z=subprocess.run(cmd,cwd=r,env=dict(os.environ,MODEL_RUNNER_INKLING_QUERY_TILE='8'),stdout=out,stderr=err)
t=(o/(label+'.stderr')).read_text();v.update(returncode=z.returncode,status='passed'if z.returncode==0 else'failed');v['rows']=[]
for g in re.finditer(r'comparison result: mode=\s*(\d+) prefill_tok_s=([0-9.]+) decode_tok_s=([0-9.]+) first_text_ms=([0-9.]+) digest=([0-9a-f]+) proposed=\s*(\d+) accepted=\s*(\d+) cache=([A-Z_]+)(?: policy_reused=(TRUE|FALSE))?',t):v['rows'].append(dict(mode=int(g[1]),prefill_tok_s=float(g[2]),decode_tok_s=float(g[3]),first_text_ms=float(g[4]),digest=g[5],proposed=int(g[6]),accepted=int(g[7]),cache=g[8],policy_reused=g[9]=='TRUE'))
v['prefix_replayed_tokens']=[int(x)for x in re.findall(r'comparison prefix replayed tokens:\s*(\d+)',t)];v['generated_counts']=[int(x)for x in re.findall(r',\s+(\d+) generated in ',t)];p.write_text(json.dumps(v,indent=2)+'\n');assert z.returncode==0 and len(v['rows'])==(8 if policy else 3),t[-3000:];print(json.dumps(v),flush=True)
