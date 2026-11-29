from pathlib import Path
import subprocess,json,hashlib,os,re,shutil,datetime,tarfile
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-four-next';sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n')
assert json.load(open(o/'training-state.json'))['status']=='passed'
f=o/'candidate';f.mkdir(exist_ok=True);base=o/'before/tests/bin/tests';exe=f/'tests/bin/tests'
for n in ['bin/model_runner','tests/bin/tests','tests/bin/no_adapter_probe']:
 p=f/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p)
q=json.load(open(o/'production-qualification/evidence.json'));assert q['status']=='passed'and q['binary_sha256']==sha(exe)
m={str(p.relative_to(r)):sha(p)for d in ['src','resources','build','tests/src','tests/fixtures/inkling2']for p in(r/d).rglob('*')if p.is_file()};save(f/'source-sha256.json',m)
with tarfile.open(f/'source.tar','w')as a:
 for n in m:a.add(r/n,arcname=n)
(f/'changes.patch').write_bytes(subprocess.check_output(['git','diff','--binary']));save(f/'binary-sha256.json',{n:sha(f/n)for n in ['bin/model_runner','tests/bin/tests','tests/bin/no_adapter_probe']})
(o/'fixture-prompt.txt').write_text('a'*2048)
def run(label,binary,prompt,turns='',tile=8,repeat_mode=0,fixture=False):
 args=[str(binary),'speed','--model',str(o/'attention-d128.gguf')if fixture else'/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf','--prompt-file',str(prompt),'--max-tokens','16'if fixture else'64','--threads','1'if fixture else'8','--batch-size','128','--arith','int8','--kv-cache','q4t','--backend','cpu','--context-size','2304'if fixture else'4608','--repeats','1','--no-cache','--memory-limit','24G','--no-bos','--repeat-penalty','1','--repack','none','--wait','5','--budget']
 if fixture:args+=['--draft-tokens','0','--ignore-eos','--warmup']
 else:args+=['--draft-model','/home/bent/models/Inkling-2-Mini-dspark-Q8_0.gguf','--draft-tokens','7','--compare-drafts','--turns',str(turns)]
 if repeat_mode:args+=['--repeat-draft-mode',str(repeat_mode)]
 cmd=['systemd-run','--user','--scope','--quiet','--unit','inkling-four-'+label,'-p','MemoryMax=20G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(o/(label+'.time'))]+args
 env=dict(os.environ,MODEL_RUNNER_INKLING_QUERY_TILE=str(tile))
 v={'status':'running','command':cmd,'binary_sha256':sha(binary),'query_tile':tile,'protocol':'One measured invocation per configuration, no concurrent build/test/model job; compressed IQ3_S/Q4T for full-model cases. Synthetic D128 fixture timings are operator diagnostics, not checkpoint throughput.'};save(o/(label+'.json'),v);print(label,flush=True)
 with(o/(label+'.stdout')).open('wb')as out,(o/(label+'.stderr')).open('wb')as err:z=subprocess.run(cmd,cwd=r,env=env,stdout=out,stderr=err)
 text=(o/(label+'.stderr')).read_text();v.update(returncode=z.returncode,status='passed'if z.returncode==0 else'failed');save(o/(label+'.json'),v);assert z.returncode==0,text[-3000:]
 if fixture:
  p=r'median of 1 runs:\s+(\d+) prompt tokens, (\d+) generated;.*?\(([0-9.]+) t/s\).*?\(([0-9.]+) t/s\).*?output ([0-9a-f]+)';matches=list(re.finditer(p,text));assert matches;texts=re.findall(r'ATTENDING\s+([0-9.]+) s',text);g=matches[-1];v.update(prefill_tok_s=float(g[3]),decode_tok_s=float(g[4]),digest=g[5],attending_seconds=float(texts[-1]));save(o/(label+'.json'),v)
 else:
  rows=[]
  for g in re.finditer(r'comparison result: mode=\s*(\d+) prefill_tok_s=([0-9.]+) decode_tok_s=([0-9.]+) first_text_ms=([0-9.]+) digest=([0-9a-f]+) proposed=\s*(\d+) accepted=\s*(\d+) cache=([A-Z_]+)(?: policy_reused=(TRUE|FALSE))?',text):
   rows.append({'mode':int(g[1]),'prefill_tok_s':float(g[2]),'decode_tok_s':float(g[3]),'first_text_ms':float(g[4]),'digest':g[5],'proposed':int(g[6]),'accepted':int(g[7]),'cache':g[8],'policy_reused':g[9]=='TRUE'})
  assert rows;v['rows']=rows;v['replayed_tokens']=[int(x)for x in re.findall(r'; replayed tokens\s+(\d+)',text)];v['prefix_replayed_tokens']=[int(x)for x in re.findall(r'comparison prefix replayed tokens:\s*(\d+)',text)];save(o/(label+'.json'),v)
 return v
# Same executable, quantization, input and CPU pool; only bounded query tiling differs.
a=run('tile8',exe,o/'fixture-prompt.txt',fixture=True);b=run('tile16',exe,o/'fixture-prompt.txt',tile=16,fixture=True);assert a['digest']==b['digest']
selected=16 if b['attending_seconds']<a['attending_seconds']*.98 else 8
save(o/'tile-decision.json',{'selected_tile':selected,'tile8':a,'tile16':b,'limitation':'Synthetic attention-dominant fixture, one measured pass per setting; full checkpoint speed not inferred.'})
turns=o/'measurement-turns';turns.mkdir(exist_ok=True)
for i,p in enumerate([o/'corpus/edit-2048.txt',o/'corpus/edit-4096.txt']):
 for mode in range(4):(turns/f'{i*4+mode+1:02}.txt').write_bytes(p.read_bytes())
a=run('baseline-nested',base,o/'corpus/edit-2048.txt',turns)
b=run('candidate-nested',exe,o/'corpus/edit-2048.txt',turns,tile=selected)
assert len(a['rows'])==len(b['rows'])==8
assert all(x['digest']==y['digest']for x,y in zip(a['rows'],b['rows']))
for mode in [3]:
 turns=o/'repeat-both';turns.mkdir(exist_ok=True)
 for i in range(8):(turns/f'{i+1:02}.txt').write_bytes((o/'corpus/edit-4096.txt').read_bytes())
 v=run('policy-'+str(mode),exe,o/'corpus/edit-4096.txt',turns,tile=selected,repeat_mode=mode)
 assert len(v['rows'])==8 and len({x['digest']for x in v['rows'][1:]})==1
save(o/'measurement-state.json',{'status':'passed','selected_tile':selected,'baseline_output_equivalence':True});print('All once-per-configuration measurements complete.',flush=True)
