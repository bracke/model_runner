from pathlib import Path
import json,re
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-fixed';a=(r/'artifacts/inkling2/vulkan-factors/packed-proof.log').read_text();b=(o/'packed-proof.log').read_text();f=(o/'failure-proof.log').read_text();load=lambda p:json.loads(p.read_text())
assert load(r/'artifacts/inkling2/vulkan-factors/candidate-source-sha256.json')['src/shaders/row_product_gsq_reference.comp']==load(o/'before/source-sha256.json')['src/shaders/row_product_gsq_reference.comp']
assert 'suite: passed' in b and 'suite: passed' in f
size=(o/'shaders/row_product_gsq_reference_iq3_s.spv').stat().st_size
m=re.search(r'FIXED_FORMAT_PIPELINE_BUILT\n\$\d+ = (\d+)\n\$\d+ = (\d+)\n\$\d+ = (\d+)',b);assert m and int(m[1])==size and int(m[2])>0 and int(m[3])>0
module=int(m[2]);pipeline=int(m[3]);dispatches=re.findall(r'IQ3_S_FIXED_FORMAT_DISPATCH (\d+)',b);assert len(dispatches)==36 and all(int(p)==pipeline for p in dispatches),len(dispatches)
address=r'(?:\(system\.address\) )?(0x[0-9a-f]+|[0-9]+)'
before=re.findall(r'FIXED_FORMAT_CLOSE_BEFORE\n\$\d+ = '+address+r'\n\$\d+ = '+address,b);after=re.findall(r'FIXED_FORMAT_CLOSE_AFTER\n\$\d+ = '+address+r'\n\$\d+ = '+address,b)
assert (pipeline,module) in [(int(p,0),int(q,0))for p,q in before] and after and all(int(p,0)==int(q,0)==0 for p,q in after)
assert 'INJECTED_FIXED_PIPELINE_ALLOCATION_FAILURE' in f and 'DESTROY_SHADER_MODULE_CALLED' in f
m=re.search(r'FAILED_FIXED_MODULE_RELEASE\n\$\d+ = (\d+)\n\$\d+ = (\d+)',f);assert m and m[1]==m[2] and int(m[1])>0
m=re.search(r'GENERIC_PIPELINE_RECOVERY\n\$\d+ = '+address+r'\n\$\d+ = '+address+r'\n\$\d+ = (\d+)',f);assert m and int(m[1],0)==int(m[2],0)==0 and int(m[3])>0
fallbacks=re.findall(r'GENERIC_FALLBACK_DISPATCH (\d+)',f);assert len(fallbacks)==144 and all(int(p)==int(m[3])for p in fallbacks)
v={'status':'passed','total_exact_values':0,'failure_exact_values':0,'saved_baseline':'artifacts/inkling2/vulkan-factors/packed-proof.log','saved_gsq_source_matches_task_start':True,'live_shader_bytes':size,'fixed_iq3_s_dispatches':len(dispatches),'close_clears_both_new_handles':True,'injected_pipeline_failure_releases_module_and_retains_generic':True}
for prefix,n in [('GSQ_BITS ',810),('GSQ_OFFSET_BITS ',2430)]:
 x=[s for s in a.splitlines()if s.startswith(prefix)];y=[s for s in b.splitlines()if s.startswith(prefix)];z=[s for s in f.splitlines()if s.startswith(prefix)];assert len(x)==len(y)==len(z)==n and x==y==z,(prefix,len(x),len(y),len(z));v[prefix.strip()]=n;v['total_exact_values']+=n;v['failure_exact_values']+=n
(o/'exact-comparison.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
