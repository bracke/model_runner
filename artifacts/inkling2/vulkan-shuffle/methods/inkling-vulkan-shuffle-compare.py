from pathlib import Path
import json,hashlib,itertools,re
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-shuffle'
a=o/'control-proof.log';b=o/'shuffle-proof.log'
for p in [a,b]:assert 'suite: passed' in p.read_text(),str(p)
control=a.read_text();candidate=b.read_text();assert 'SIMULATED_NO_SHUFFLE' in control and 'RETAINED_WAVE_MODULE_CREATED' in control and 'SHUFFLE_MODULE_CREATED' not in control;assert 'SHUFFLE_MODULE_CREATED' in candidate and 'RETAINED_WAVE_MODULE_CREATED' not in candidate
assert re.search(r'SHUFFLE_CAPABILITY\n\$\d+ = true',candidate)
assert re.search(r'FULL_SUBGROUP_PIPELINE_REQUEST\n\$\d+ = 64\n\$\d+ = 2',candidate)
newbytes=(o/'shaders/attention_packed_shuffle_128.spv').stat().st_size;oldbytes=(o/'shaders/attention_packed_wave_128.spv').stat().st_size
assert re.search(r'SHUFFLE_MODULE_CREATED\n\$\d+ = '+str(newbytes),candidate)
assert re.search(r'RETAINED_WAVE_MODULE_CREATED\n\$\d+ = '+str(oldbytes),control)
count=0;cases=set();digest=hashlib.sha256()
with a.open()as x,b.open()as y:
 for u,v in itertools.zip_longest((s for s in x if s.startswith('ATTENTION_BITS ')),(s for s in y if s.startswith('ATTENTION_BITS '))):
  assert u==v and u is not None,(count,u,v)
  count+=1;cases.add(tuple(u.split()[1:-2]));digest.update(u.encode())
assert count==534528 and len(cases)==56,(count,len(cases))
v={'status':'passed','total_exact_values':count,'cases':len(cases),'ordered_value_lines_sha256':digest.hexdigest(),'candidate_shader_bytes':newbytes,'retained_shader_bytes':oldbytes,'method':'Same final test binary and fixture inputs; real reported shuffle selects the new shader, GDB simulates missing shuffle to select byte-identical retained wave shader. Every ordered diagnostic key/value line is equal, with full64 stage flag2 confirmed.','case_dimensions':{'batches':[2,3,7,8,9,17,128],'origins':[0,97],'windows':[0,65],'causal':[False,True]}}
(o/'exact-comparison.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
