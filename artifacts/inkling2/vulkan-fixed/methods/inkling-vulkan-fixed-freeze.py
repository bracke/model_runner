from pathlib import Path
import hashlib,json,subprocess,shutil
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-fixed';c=o/'candidate';c.mkdir(exist_ok=True)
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
g=load(o/'shaders/generation.json');assert len(g)==169 and sum(v['new']for v in g)==1 and all(v['new']or v['before_sha256']==v['sha256']for v in g)
exact=load(o/'exact-comparison.json');assert exact['status']=='passed' and exact['total_exact_values']==3240 and exact['failure_exact_values']==3240 and exact['fixed_iq3_s_dispatches']==36 and exact['close_clears_both_new_handles'] and exact['injected_pipeline_failure_releases_module_and_retains_generic']
integrity={'focused_cases':81,'unchanged_original_fixtures':254,'protected_kernel_sha256':cur[k],'gcov_runtime_symbols':False,'old_spirv_variants_unchanged':168,'new_spirv_variants':1,'exact_native_fixture_values':3240,'exact_fallback_fixture_values':3240,'confirmed_fixed_iq3_s_dispatches':36,'close_clears_new_handles':True,'injected_pipeline_failure_releases_module':True,'generic_pipeline_retained_on_specialization_failure':True,'additional_owned_shader_pipeline_pairs':1,'persistent_tensor_buffer_bytes_added':0,'changes_to_float_fma_or_final_fold':False}
for n,v in [('source-sha256.json',cur),('binary-sha256.json',bins),('integrity.json',integrity)]: (c/n).write_text(json.dumps(v,indent=2)+'\n')
print(json.dumps({'frozen':bins,'changed':[n for n in cur if cur[n]!=base[n]],'integrity':integrity},indent=2))
