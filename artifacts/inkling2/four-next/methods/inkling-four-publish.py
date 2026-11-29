from pathlib import Path
import json,re,hashlib,subprocess,shutil,tarfile,datetime
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-four-next';dest=r/'artifacts/inkling2/four-next';dest.mkdir(exist_ok=True);sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n')
assert json.load(open(o/'measurement-state.json'))['status']=='passed';q=json.load(open(o/'production-qualification/evidence.json'));assert q['status']=='passed'and sum(x['count']for x in q['cases'])==80
old=json.load(open(r/'artifacts/inkling2/obj/gsq-ngram-vulkan/retained-frozen/source-sha256.json'))
for n,h in old.items():
 if n.startswith('tests/fixtures/inkling2/')or n=='src/library/model_runner-quantization-integers-kernels.adb':assert sha(r/n)==h
pins=json.load(open(o/'candidate/source-sha256.json'));assert all(sha(r/n)==h for n,h in pins.items())
for n,h in json.load(open(o/'candidate/binary-sha256.json')).items():assert sha(r/n)==h
measurements={}
for label in ['tile8','tile16','baseline-nested','candidate-nested','policy-3']:
 v=json.load(open(o/(label+'.json')));assert v['status']=='passed';log=(o/(label+'.stderr')).read_text()
 if 'rows'in v:
  counts=list(re.finditer(r'  turn\s+(\d+):\s*(\d+) new prompt tokens of\s*(\d+), ([0-9.]+) s reading them,\s*(\d+) generated in ([0-9.]+) s',log));assert len(counts)==len(v['rows'])
  for row,g in zip(v['rows'],counts):row.update(turn=int(g[1]),new_prompt_tokens=int(g[2]),prompt_tokens=int(g[3]),reused_prompt_tokens=int(g[3])-int(g[2]),prefill_seconds=float(g[4]),generated_tokens=int(g[5]),decode_seconds=float(g[6]))
  if label=='policy-3':assert len({(x['digest'],x['generated_tokens'])for x in v['rows'][1:]})==1
  else:
   for i in [0,4]:assert len({(x['digest'],x['generated_tokens'])for x in v['rows'][i+1:i+4]})==1
  save(o/(label+'.json'),v)
 peak=re.search(r'Maximum resident set size \(kbytes\): (\d+)',(o/(label+'.time')).read_text())
 if peak:v['maximum_rss_gib']=round(int(peak[1])/1024/1024,3)
 measurements[label]=v
 for suffix in ['json','stdout','stderr','time']:shutil.copy2(o/(label+'.'+suffix),dest/(label+'.'+suffix))
a=measurements['baseline-nested']['rows'];b=measurements['candidate-nested']['rows'];assert all((x['digest'],x['generated_tokens'])==(y['digest'],y['generated_tokens'])for x,y in zip(a,b))
for name in ['source-sha256.json','binary-sha256.json']:shutil.copy2(o/'candidate'/name,dest/name)
for name in ['build-environment.json','profile-sha256.json','tile-decision.json','training-command.json']:shutil.copy2(o/name,dest/name)
with tarfile.open(dest/'profiles.tar','w')as ar:
 for p in(o/'pgo-data').rglob('*.gcda'):ar.add(p,arcname=str(p.relative_to(o/'pgo-data')))
for case in q['cases']:
 p=r/case['log'];d=dest/'qualification'/p.name;d.parent.mkdir(exist_ok=True);shutil.copy2(p,d);case['original_log']=case['log'];case['log']=str(d.relative_to(r))
save(dest/'qualification.json',q)
for n in ['training-qualification.log','coding-training.log','production-build.log','production-tests.log','production-probe.log','production-qualification.log']:shutil.copy2(o/n,dest/n)
for p in(o/'corpus').iterdir():
 if p.name in ['edit-2048.txt','edit-4096.txt','manifest.json','tool-compact.txt','tool-training-manifest.json']:
  d=dest/'corpus';d.mkdir(exist_ok=True);shutil.copy2(p,d/p.name)
for n in ['prefix','tests-tile','policy','memory-fix','corpus','build','train','measure','short-tool']:
 p=Path('/tmp')/('inkling-four-'+n+'.py')
 if p.exists():d=dest/'methods';d.mkdir(exist_ok=True);shutil.copy2(p,d/p.name)
v={'schema':'model_runner.inkling2_four_next.v1','status':'completed once-per-configuration comparisons','weights':'GSQ-RCO IQ3_S','cache':'Q4T','loops':3,'repack':'none','qualified_cases':80,'compiler_profiles':'Fresh decoder and CPU profiles on2K/4K edits and912-token tool input; atomic instrumented training rates excluded from throughput evidence.','measurements':measurements,'selected_query_tile':json.load(open(o/'tile-decision.json'))['selected_tile'],'evidence_bundle':str(dest.relative_to(r)),'limitations':['One measured invocation per configuration; no repeatability estimate.','Synthetic D128 operator rates are not full-checkpoint rates.','Source and fresh compiler-profile effects are coupled in the native baseline comparison.','Native output equality is self-consistency, not new independent full-checkpoint conformance.','Focused checks, not full release qualification.']}
save(r/'docs/inkling2-four-next-evidence.json',v);save(o/'state.json',{'status':'completed','evidence':'docs/inkling2-four-next-evidence.json','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat()});print('All source/binary pins, fixture hashes,80 focused checks and output counts/digests verified.',flush=True)
