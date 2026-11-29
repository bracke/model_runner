from pathlib import Path
import subprocess,json,hashlib,datetime,tarfile,shutil,re
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan';f=o/'retained-frozen';f.mkdir(exist_ok=True);sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');now=lambda:datetime.datetime.now(datetime.timezone.utc).isoformat()
q=json.load(open(o/'observer-qualification/evidence.json'));assert q['status']=='passed' and q['binary_sha256']==sha(r/'tests/bin/tests')
old=json.load(open(o/'ngram-frozen/source-sha256.json'));m={n:sha(r/n)for n in old}
for n,h in old.items():
 if n.startswith('tests/fixtures/inkling2/'):assert m[n]==h
assert m['src/library/model_runner-quantization-integers-kernels.adb']=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
for p in(o/'vulkan-before').rglob('*'):
 if p.is_file():assert sha(r/p.relative_to(o/'vulkan-before'))==sha(p)
save(f/'source-sha256.json',m)
with tarfile.open(f/'source.tar','w')as a:
 for n in m:a.add(r/n,arcname=n)
pins={}
for n in ['bin/model_runner','tests/bin/tests','tests/bin/no_adapter_probe']:
 p=f/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p);pins[n]=sha(p)
save(f/'binary-sha256.json',pins);save(f/'qualification.json',q);(f/'changes.patch').write_bytes(subprocess.check_output(['git','diff','--binary']))
args=[str(f/'tests/bin/tests'),'speed','--model','/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf','--draft-model','/home/bent/models/Inkling-2-Mini-dspark-Q8_0.gguf','--prompt-file',str(o/'corpus/edit-16384.txt'),'--turns',str(o/'coding-long-turns'),'--compare-drafts','--draft-tokens','7','--max-tokens','128','--threads','8','--batch-size','128','--arith','int8','--kv-cache','q4t','--backend','cpu','--context-size','33664','--repeats','1','--no-cache','--memory-limit','24G','--no-bos','--repeat-penalty','1','--repack','none','--wait','5','--budget']
cmd=['systemd-run','--user','--scope','--quiet','--unit','inkling-long-code-comparison','-p','MemoryMax=20G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(o/'coding-long.time')]+args
v={'status':'running','started_at':now(),'command':cmd,'binary_sha256':pins['tests/bin/tests'],'source_manifest':str((f/'source-sha256.json').relative_to(r)),'prompt_manifest':str((o/'corpus/long-manifest.json').relative_to(r)),'protocol':'One priming turn followed by one measured plain/DSpark/ngram turn per depth, one native target session, full identical prompts within each group, nested repository prefixes across depths. No concurrent build/test/model job. Compressed IQ3_S, Q4T, int8, no repack, eight workers, batch128, maximum128generated tokens and normal EOS. Actual new/reused tokens reported separately; priming is not part of the mode comparison.'};save(o/'coding-long-evidence.json',v)
with(o/'coding-long.stdout').open('wb')as out,(o/'coding-long.stderr').open('wb')as err:z=subprocess.run(cmd,cwd=r,stdout=out,stderr=err)
v.update(returncode=z.returncode,finished_at=now());save(o/'coding-long-evidence.json',v)
assert z.returncode==0,(o/'coding-long.stderr').read_text()[-4000:]
text=(o/'coding-long.stderr').read_text();pattern=r'comparison result: mode=\s*(\d+) prefill_tok_s=\s*([0-9.]+) decode_tok_s=\s*([0-9.]+) first_text_ms=\s*([0-9.]+) digest=([0-9a-f]+) proposed=\s*(\d+) accepted=\s*(\d+) cache=([A-Z_]+)'
rows=[]
for i,g in enumerate(re.finditer(pattern,text)):
 rows.append({'turn':i+1,'mode':int(g[1]),'prefill_tok_s':float(g[2]),'decode_tok_s':float(g[3]),'first_text_ms':float(g[4]),'digest':g[5],'proposed':int(g[6]),'accepted':int(g[7]),'cache':g[8]})
assert len(rows)==8,text[-5000:]
v['rows']=rows;v['output_equivalence']=all(len({x['digest']for x in rows[i+1:i+4]})==1 for i in [0,4]);v['status']='passed'if v['output_equivalence']else'output_mismatch';save(o/'coding-long-evidence.json',v);assert v['output_equivalence'];print(json.dumps(rows,indent=2),flush=True)
