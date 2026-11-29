from pathlib import Path
import json,re
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-factors';control=r/'artifacts/inkling2/vulkan-small';load=lambda p:json.loads(p.read_text())
assert load(control/'candidate-source-sha256.json')['src/shaders/row_product_gsq_reference.comp']==load(o/'before/source-sha256.json')['src/shaders/row_product_gsq_reference.comp']
a=(control/'packed-proof.log').read_text();b=(o/'packed-proof.log').read_text();assert 'suite: passed' in b and 'GSQ_PIPELINE_BUILT' in b
size=(o/'shaders/row_product_gsq_reference_dots.spv').stat().st_size;assert re.search(r'GSQ_PIPELINE_BUILT\n\$\d+ = '+str(size),b)
v={'status':'passed','total_exact_values':0,'saved_baseline':'artifacts/inkling2/vulkan-small/packed-proof.log','saved_gsq_source_matches_task_start':True,'live_shader_bytes':size}
for prefix,n in [('GSQ_BITS ',810),('GSQ_OFFSET_BITS ',2430)]:
 x=[s for s in a.splitlines()if s.startswith(prefix)];y=[s for s in b.splitlines()if s.startswith(prefix)];assert len(x)==len(y)==n and x==y,(prefix,len(x),len(y));v[prefix.strip()]=n;v['total_exact_values']+=n
(o/'exact-comparison.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
