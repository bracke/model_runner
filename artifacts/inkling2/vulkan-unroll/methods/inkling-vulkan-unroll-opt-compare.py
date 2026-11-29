from pathlib import Path
import json,re
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-unroll-opt';control=r/'artifacts/inkling2/vulkan-fixed';load=lambda p:json.loads(p.read_text())
assert load(control/'candidate-source-sha256.json')['src/shaders/row_product_gsq_reference.comp']==load(o/'before/source-sha256.json')['src/shaders/row_product_gsq_reference.comp']
a=(control/'packed-proof.log').read_text();b=(o/'packed-proof.log').read_text();assert 'suite: passed' in b
size=(o/'shaders/row_product_gsq_reference_iq3_s.spv').stat().st_size;m=re.search(r'UNROLLED_IQ3_S_PIPELINE_BUILT\n\$\d+ = (\d+)\n\$\d+ = (\d+)\n\$\d+ = (\d+)',b);assert m and int(m[1])==size and int(m[2])>0 and int(m[3])>0
v={'status':'passed','total_exact_values':0,'saved_baseline':'artifacts/inkling2/vulkan-fixed/packed-proof.log','saved_gsq_source_matches_task_start':True,'live_shader_bytes':size}
for prefix,n in [('GSQ_BITS ',810),('GSQ_OFFSET_BITS ',2430)]:
 x=[s for s in a.splitlines()if s.startswith(prefix)];y=[s for s in b.splitlines()if s.startswith(prefix)];assert len(x)==len(y)==n and x==y,(prefix,len(x),len(y));v[prefix.strip()]=n;v['total_exact_values']+=n
(o/'exact-comparison.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
