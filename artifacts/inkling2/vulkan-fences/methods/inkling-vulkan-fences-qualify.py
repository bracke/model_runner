from pathlib import Path
import json,subprocess,hashlib,os,re,collections
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-fences/qualification';o.mkdir(exist_ok=True)
old=json.loads((r/'artifacts/inkling2/obj/gsq-four-next/production-qualification/evidence.json').read_text())
binary=hashlib.sha256((r/'tests/bin/tests').read_bytes()).hexdigest();ep=o/'evidence.json';prior=json.loads(ep.read_text())if ep.exists()else{}
previous={c['filter']:c for c in prior.get('cases',[])if c['returncode']==0}if prior.get('binary_sha256')==binary else{}
e={'status':'running','binary_sha256':binary,'validation_layer':'VK_LAYER_KHRONOS_validation','synchronization_validation_enabled':True,'known_unmodified_initialization_issue':'VUID-RuntimeSpirv-LocalSizeId-06434: unchanged shaders use LocalSizeId without maintenance4 feature enabled','cases':[]}
for i,c in enumerate(old['cases']+[{'filter':'the platform layer : an open device has a stable identity and its reported capabilities'}]):
 p=o/f'{i:02}.log';f=c['filter'];cached=f in previous and p.exists()
 if not cached:
  with p.open('wb')as out:z=subprocess.run([str(r/'tests/bin/tests'),'test','--only',f,'--timed'],cwd=r/'tests',env=dict(os.environ,MODEL_RUNNER_INKLING_REFERENCE_GPU='1',MODEL_RUNNER_INKLING_VALUE_TILE='8',VK_INSTANCE_LAYERS='VK_LAYER_KHRONOS_validation',VK_LAYER_ENABLES='VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT'),stdout=out,stderr=subprocess.STDOUT,timeout=300)
  rc=z.returncode
 else:rc=previous[f]['returncode']
 t=p.read_text();m=re.search(r'Total Tests Run:\s+(\d+)',t);ids=collections.Counter(re.findall(r'Validation Error: \[ ([^]]+) \]',t));legacy=json.loads((o.parent/'legacy-attention-control.json').read_text());known_legacy=f==legacy['filter'] and dict(ids)==legacy['diagnostic_counts'] and legacy['AUnit_passed']
 unexpected=set(ids)-({'VUID-RuntimeSpirv-LocalSizeId-06434','SYNC-HAZARD-WRITE-AFTER-READ','SYNC-HAZARD-READ-AFTER-WRITE'}if known_legacy else {'VUID-RuntimeSpirv-LocalSizeId-06434'})
 e['cases'].append({'filter':f,'count':int(m[1])if m else 0,'returncode':rc,'log':str(p.relative_to(r)),'preexisting_initialization_validation_errors':dict(ids),'synchronization_hazards':t.count('SYNC-HAZARD'),'same_as_frozen_legacy_control':known_legacy,'reused_same_binary_log':cached});ep.write_text(json.dumps(e,indent=2)+'\n');print(f,rc,flush=True)
 if rc or not m or int(m[1])==0 or unexpected or ('SYNC-HAZARD' in t and not known_legacy):e['status']='failed';ep.write_text(json.dumps(e,indent=2)+'\n');raise RuntimeError(t[-3500:])
e['status']='passed';e['total']=sum(c['count']for c in e['cases']);ep.write_text(json.dumps(e,indent=2)+'\n');print('Passed',e['total'],'focused cases; known initialization issue recorded separately.',flush=True)
