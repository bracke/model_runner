from pathlib import Path
import hashlib,json,shutil,subprocess,re,collections
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-fences';c=o/'candidate';c.mkdir(exist_ok=True)
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();load=lambda p:json.loads(p.read_text())
base=load(o/'before/source-sha256.json');cur={n:sha(r/n)for n in base};q=load(o/'qualification/evidence.json');assert q['status']=='passed' and q['total']==82
expected=['src/library/model_runner-platform-device-products-run.adb','src/library/model_runner-platform-device-products.adb','src/library/model_runner-platform-device-products.ads','tests/src/tests-inkling_cases.adb']
assert sorted(n for n in cur if cur[n]!=base[n])==sorted(expected)
for n in ['bin/model_runner','tests/bin/tests']:
 p=c/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p)
bins={n:sha(r/n)for n in ['bin/model_runner','tests/bin/tests']};assert bins['tests/bin/tests']==q['binary_sha256']
for n in bins:
 assert sha(c/n)==bins[n]
 z=subprocess.run(['nm',str(c/n)],capture_output=True,text=True,check=True);assert not any(s.split()[-1].startswith('__gcov')for s in z.stdout.splitlines()if s.split())
fixtures=[n for n in base if n.startswith('tests/fixtures/inkling2/')];assert len(fixtures)==254 and all(cur[n]==base[n]for n in fixtures)
k='src/library/model_runner-quantization-integers-kernels.adb';assert cur[k]==base[k]=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
assert all(cur[n]==base[n]for n in base if n.startswith('src/shaders/')or n.startswith('src/library/model_runner-shaders'))
logs='\n'.join((r/case['log']).read_text()for case in q['cases']);assert 'SYNC-HAZARD' not in (o/'qualification/00.log').read_text()
ids=collections.Counter(re.findall(r'Validation Error: \[ ([^]]+) \]',logs));assert set(ids)<= {'VUID-RuntimeSpirv-LocalSizeId-06434','SYNC-HAZARD-WRITE-AFTER-READ','SYNC-HAZARD-READ-AFTER-WRITE'}
assert all(c['synchronization_hazards']==0 or c['same_as_frozen_legacy_control']for c in q['cases'])
integrity={'focused_cases':82,'unchanged_original_fixtures':254,'protected_kernel_sha256':cur[k],'gcov_runtime_symbols':False,'all_shader_inputs_unchanged':True,'embedded_spirv_variants_unchanged':169,'gpu_allocation_bytes_added':0,'engine_diagnostic_fields_added':'one Natural counter','round_buffer_bytes_unchanged':8388608,'cache_validity':'local to each Run','interleaved_success_cases':61,'interleaved_bitwise_output_comparisons':55488,'cancelled_cases_with_fresh_run_recovery':20,'unchained_width_refusals':5,'barrier_assertions':'one redundant barrier skipped per chained-width interleaved run; none skipped for independent-input or oversized single-region fixture; required overwrite barriers retained','synchronization_validation_requested':'VK_LAYER_KHRONOS_validation with VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT','native_inkling_synchronization_hazards':0,'all_validation_diagnostic_counts':dict(ids),'preexisting_ordinary_attention_diagnostics':load(o/'legacy-attention-control.json'),'new_validation_errors':0,'changes_to_quantization_or_float_arithmetic':False}
for n,v in [('source-sha256.json',cur),('binary-sha256.json',bins),('integrity.json',integrity)]: (c/n).write_text(json.dumps(v,indent=2)+'\n')
print(json.dumps({'frozen':bins,'integrity':integrity},indent=2))
