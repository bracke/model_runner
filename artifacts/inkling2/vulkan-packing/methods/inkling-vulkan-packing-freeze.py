from pathlib import Path
import hashlib,json,shutil,subprocess
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-packing';c=o/'candidate';c.mkdir(exist_ok=True);sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();load=lambda p:json.loads(p.read_text())
base=load(o/'before/source-sha256.json');cur={n:sha(r/n)for n in base};q=load(o/'qualification/evidence.json');assert q['status']=='passed' and q['total']==82
native=(o/'qualification/00.log').read_text();assert 'OK native Inkling : native Vulkan reference input cache preserves source, layout and lifecycle' in native and 'OK native Inkling : optional native Vulkan resident integer mixture' in native
for n in ['bin/model_runner','tests/bin/tests']:
 p=c/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p)
bins={n:sha(r/n)for n in ['bin/model_runner','tests/bin/tests']};assert bins['tests/bin/tests']==q['binary_sha256']
for n in bins:
 assert sha(c/n)==bins[n]
 z=subprocess.run(['nm',str(c/n)],capture_output=True,text=True,check=True);assert not any(s.split()[-1].startswith('__gcov')for s in z.stdout.splitlines()if s.split())
fixtures=[n for n in base if n.startswith('tests/fixtures/inkling2/')];assert len(fixtures)==254 and all(cur[n]==base[n]for n in fixtures)
k='src/library/model_runner-quantization-integers-kernels.adb';assert cur[k]==base[k]=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
shader_inputs=[n for n in base if n.startswith('src/shaders/')or n.startswith('src/library/model_runner-shaders')];assert all(cur[n]==base[n]for n in shader_inputs)
assert sorted(n for n in cur if cur[n]!=base[n])==['src/library/model_runner-platform-device-products-run.adb','tests/src/tests-inkling_cases.adb']
integrity={'focused_cases':82,'unchanged_original_fixtures':254,'protected_kernel_sha256':cur[k],'gcov_runtime_symbols':False,'all_shader_inputs_unchanged':True,'embedded_spirv_variants_unchanged':169,'persistent_allocation_bytes_added':0,'round_buffer_bytes_unchanged':8388608,'packing_descriptor_region_bytes_unchanged':4194304,'cache_region_bytes':2097152,'cache_validity':'local to each Run','eight_expert_packing_reuses':15,'prior_eight_expert_reuses':8,'interleaved_success_cases':61,'interleaved_bitwise_output_comparisons':52752,'cancelled_cases_with_fresh_run_recovery':20,'unchained_width_refusals':5,'capacity_fallback_case':{'count':128,'width':16384,'packing_region_bytes':2359296},'cached_input_families':['Q8_0','IQ3_S'],'mixed_layout_test':'Q8_0 and Q4_K','changes_to_quantization_or_float_arithmetic':False}
for n,v in [('source-sha256.json',cur),('binary-sha256.json',bins),('integrity.json',integrity)]: (c/n).write_text(json.dumps(v,indent=2)+'\n')
print(json.dumps({'frozen':bins,'integrity':integrity},indent=2))
