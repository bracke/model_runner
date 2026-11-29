from pathlib import Path
import json,hashlib,shutil,tarfile,difflib,re,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-pause-attention';d=r/'artifacts/inkling2/pause-attention';d.mkdir(exist_ok=True);sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();load=lambda p:json.loads(p.read_text());save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n')
ms={n:load(o/(n+'.json'))for n in ['baseline','candidate','value-tile-1','value-tile-8']};assert all(v['status']=='passed'for v in ms.values())
for x,y in zip(ms['baseline']['rows'],ms['candidate']['rows']):assert x['digest']==y['digest']
counts={}
for n in ['baseline','candidate']:
 counts[n]=[int(x)for x in re.findall(r',\s+(\d+) generated in ',(o/(n+'.stderr')).read_text())];assert counts[n]==[1,64,64,64]
assert ms['value-tile-1']['digest']==ms['value-tile-8']['digest'];assert ms['value-tile-1']['generated_tokens']==ms['value-tile-8']['generated_tokens']==128
before=load(o/'before/source-sha256.json');candidate=load(o/'candidate/source-sha256.json');assert all(sha(r/n)==h for n,h in before.items())
patch=[];changed=[n for n,h in candidate.items()if h!=before[n]]
with tarfile.open(o/'candidate/source.tar')as new,tarfile.open(r/'artifacts/inkling2/obj/gsq-four-next/candidate/source.tar')as old:
 for n in changed:
  p=o/'before'/n;a=p.read_bytes()if p.exists()else old.extractfile(n).read();b=new.extractfile(n).read();assert hashlib.sha256(a).hexdigest()==before[n]and hashlib.sha256(b).hexdigest()==candidate[n]
  patch.extend(difflib.unified_diff(a.decode().splitlines(True),b.decode().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
(d/'rejected-candidate.patch').write_text(''.join(patch));shutil.copy2(o/'before/source-sha256.json',d/'baseline-source-sha256.json');shutil.copy2(o/'candidate/source-sha256.json',d/'candidate-source-sha256.json');shutil.copy2(o/'candidate/binary-sha256.json',d/'candidate-binary-sha256.json')
for n in ms:
 for ext in ['json','stderr','stdout','time']:
  p=o/(n+'.'+ext)
  if p.exists():shutil.copy2(p,d/p.name)
for n in ['synthetic-provenance.json','baseline-build.log','tile-build-fixed.log']:
 shutil.copy2(o/n,d/n)
for n in ['llama','backend-cpu']:shutil.copy2(o/('candidate/'+n+'-switches.json'),d/(n+'-switches.json'))
q=d/'qualification';q.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,q/p.name)
for n in ['pause-native-test.log','pause-generation-test.log','value-tile-test.log']:shutil.copy2(o/n,d/n)
m=d/'methods';m.mkdir(exist_ok=True)
for n in ['inkling-pause-measure.py','inkling-value-measure.py','inkling-pause-qualify.py','inkling-pause-select.py','inkling-pause-publish.py']:
 shutil.copy2(Path('/tmp')/n,m/n)
restored={n:sha(r/n)for n in ['bin/model_runner','tests/bin/tests','tests/bin/no_adapter_probe']};save(d/'restored-binary-sha256.json',restored)
qv=load(q/'evidence.json');assert qv['status']=='passed'and qv['total']==80
record={'schema':'model_runner.inkling2_pause_attention.v1','status':'completed; both candidates rejected; previous production source and profiled binaries restored','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'weights':'GSQ-RCO IQ3_S','cache':'Q4T','loops':3,'controlled_build_pgo':'off for both builds; previous selected profiled binaries restored afterward','measurements':ms,'generated_counts':counts,'qualification':{'focused_cases':80,'evidence':str((q/'evidence.json').relative_to(r)),'scope':'Rejected candidate checks, including independent tiny DSpark proposals/logits, deferred rewind/cancel, forced generation pause/resume, exact D128 Q4T decode and CPU/Vulkan regression.'},'selection':{'deferred_dspark':'rejected; no demonstrated decode gain, additional 4.5MiB bounded workspace unnecessary','q4t_value_tile':'rejected; synthetic 8K decode slower; no full-checkpoint speedup claimed','previous_selected_evidence':'docs/inkling2-gsq-selected-evidence.json','production_source_restored':True,'production_source_manifest':str((d/'baseline-source-sha256.json').relative_to(r)),'production_binaries_restored':restored,'protected_kernel_sha256':'c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5','original_fixture_files_unchanged':254},'candidate_patch':str((d/'rejected-candidate.patch').relative_to(r)),'limitations':['One measured invocation per configuration; no repeatability or statistical significance claim.','Full-model paired control uses 4K coding input; synthetic operator comparison uses 8K and Q8_0 weights with Q4T.','Candidate prefill and decode rates do not establish an improvement; source and binaries were restored.','No full release suite or new independent full-checkpoint conformance run.']}
save(r/'docs/inkling2-pause-attention-evidence.json',record)
sel=r/'docs/inkling2-gsq-selected-evidence.json';v=load(sel);v['pause_attention_evaluation']='docs/inkling2-pause-attention-evidence.json';save(sel,v)
save(o/'state.json',{'status':'completed; both candidates rejected; prior selected baseline restored','evidence':'docs/inkling2-pause-attention-evidence.json','measured_configurations':4,'qualified_cases':80,'running_jobs':False})
print('Saved negative results, exact commands, candidate patch, qualified manifests and restored binary hashes.')
