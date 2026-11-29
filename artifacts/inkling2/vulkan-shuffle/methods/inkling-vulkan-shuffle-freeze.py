from pathlib import Path
import hashlib,json,subprocess,shutil
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-shuffle';c=o/'candidate';c.mkdir(exist_ok=True)
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();load=lambda p:json.loads(p.read_text())
base=load(o/'before/source-sha256.json');cur={n:sha(r/n)for n in base};q=load(o/'qualification/evidence.json');assert q['status']=='passed' and q['total']==81
for n in ['bin/model_runner','tests/bin/tests']:
 p=c/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p)
bins={n:sha(r/n)for n in ['bin/model_runner','tests/bin/tests']};assert bins['tests/bin/tests']==q['binary_sha256']
for n in bins:
 assert sha(c/n)==bins[n]
 z=subprocess.run(['nm',str(c/n)],capture_output=True,text=True,check=True);assert not any(s.split()[-1].startswith('__gcov')for s in z.stdout.splitlines()if s.split())
fixtures=[n for n in base if n.startswith('tests/fixtures/inkling2/')];assert len(fixtures)==254 and all(cur[n]==base[n]for n in fixtures)
k='src/library/model_runner-quantization-integers-kernels.adb';assert cur[k]==base[k]=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
g=load(o/'shaders/generation.json');assert len(g)==168 and sum(v['new']for v in g)==1 and all(v['new']or v['before_sha256']==v['sha256']for v in g)
exact=load(o/'exact-comparison.json');assert exact['status']=='passed' and exact['total_exact_values']==534528 and exact['cases']==56
proof=(o/'shuffle-proof.log').read_text();assert 'suite: passed' in proof and 'SHUFFLE_MODULE_CREATED' in proof and 'RETAINED_WAVE_MODULE_CREATED' not in proof
control=(o/'control-proof.log').read_text();assert 'suite: passed' in control and 'RETAINED_WAVE_MODULE_CREATED' in control and 'SIMULATED_NO_SHUFFLE' in control and 'SHUFFLE_MODULE_CREATED' not in control
integrity={'focused_cases':81,'unchanged_original_fixtures':254,'protected_kernel_sha256':cur[k],'gcov_runtime_symbols':False,'old_spirv_variants_unchanged':167,'new_spirv_variants':1,'exact_attention_values':534528,'attention_cases':56,'required_full_subgroup_width':64,'reported_shuffle_capability':True,'simulated_missing_shuffle_fallback':'passed','shared_weight_tile_bytes_removed':2048,'weight_handoff_barriers_removed_per_tile':2,'persistent_tensor_buffer_bytes_added':0,'changes_to_float_value_accumulation_order':False}
for n,v in [('source-sha256.json',cur),('binary-sha256.json',bins),('integrity.json',integrity)]: (c/n).write_text(json.dumps(v,indent=2)+'\n')
print(json.dumps({'frozen':bins,'changed':[n for n in cur if cur[n]!=base[n]],'integrity':integrity},indent=2))
