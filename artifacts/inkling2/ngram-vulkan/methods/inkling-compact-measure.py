from pathlib import Path
import json,hashlib,subprocess,shutil,tarfile,datetime,re
r=Path.cwd();root=r/'artifacts/inkling2/obj/gsq-ngram-vulkan';o=root/'compact';sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
assert json.load(open(o/'flow.json'))['status']=='passed';q=json.load(open(o/'final-qualification/evidence.json'));assert q['status']=='passed' and q['binary_sha256']==sha(r/'tests/bin/tests')
old=json.load(open(root/'ngram-frozen/source-sha256.json'));pins={n:sha(r/n)for n in old}
for n,h in old.items():
 if n.startswith('tests/fixtures/inkling2/'):assert pins[n]==h
assert pins['src/library/model_runner-quantization-integers-kernels.adb']=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
save(o/'source-sha256.json',pins)
with tarfile.open(o/'source.tar','w')as a:
 for n in pins:a.add(r/n,arcname=n)
binaries={}
for n in ['bin/model_runner','tests/bin/tests','tests/bin/no_adapter_probe']:
 nm=subprocess.check_output(['nm','--defined-only',str(r/n)],text=True);assert not any(x in nm for x in ['__gcov_init','__gcov_exit','__gcov_merge']);p=o/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p);binaries[n]=sha(p)
save(o/'binary-sha256.json',binaries);(o/'changes.patch').write_bytes(subprocess.check_output(['git','diff','--binary']))
args=['speed','--model','/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf','--prompt-file',str(root/'render-sample.txt'),'--draft-tokens','0','--max-tokens','16','--threads','8','--batch-size','128','--arith','int8','--kv-cache','q4t','--backend','device','--device-memory','4G','--expert-cache','512M','--context-size','512','--repeats','1','--warmup','--no-cache','--memory-limit','24G','--no-bos','--repeat-penalty','1','--repack','none','--no-paged','--wait','5','--budget']
cmd=['systemd-run','--user','--scope','--quiet','--unit','inkling-bias-gpu-after','-p','MemoryMax=20G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(root/'gpu-after.time'),str(o/'tests/bin/tests')]+args
v={'status':'running','command':cmd,'protocol':'One warmup and one measured short 42-token/16-output GPU pass per binary. Same compressed IQ3_S/Q4T and 4G device/512M expert budgets, no repack. No concurrent build/test/model job. This is a bounded end-to-end sanity/performance comparison, not a long-context Vulkan measurement.','before_binary_sha256':json.load(open(root/'ngram-frozen/binary-sha256.json'))['tests/bin/tests'],'after_binary_sha256':binaries['tests/bin/tests']};save(o/'measurement.json',v)
with(root/'gpu-after.stdout').open('wb')as f,(root/'gpu-after.stderr').open('wb')as e:z=subprocess.run(cmd,cwd=r,stdout=f,stderr=e)
assert z.returncode==0,(root/'gpu-after.stderr').read_text()[-4000:]
pattern=r'median of 1 runs:\s+(\d+) prompt tokens, (\d+) generated;.*? ([0-9.]+) s evaluating the prompt \(([0-9.]+) t/s\) and ([0-9.]+) s generating \(([0-9.]+) t/s\).*?output ([0-9a-f]+)'
for label in ['before','after']:
 matches=list(re.finditer(pattern,(root/('gpu-'+label+'.stderr')).read_text()));assert matches;g=matches[-1]
 v[label]={'prompt_tokens':int(g[1]),'generated_tokens':int(g[2]),'prefill_seconds':float(g[3]),'prefill_tok_s':float(g[4]),'decode_seconds':float(g[5]),'decode_tok_s':float(g[6]),'digest':g[7]}
v.update(status='passed',output_equivalence=v['before']['digest']==v['after']['digest']);save(o/'measurement.json',v);assert v['output_equivalence'];print(json.dumps({k:v[k]for k in ['before','after','output_equivalence']},indent=2),flush=True)
