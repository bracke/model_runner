from pathlib import Path
import hashlib,json,subprocess
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-factors';c=o/'candidate';c.mkdir(exist_ok=True)
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
base=json.loads((o/'before/source-sha256.json').read_text());cur={n:sha(r/n)for n in base};q=json.loads((o/'qualification/evidence.json').read_text());assert q['status']=='passed'and q['total']==81
import shutil
for n in ['bin/model_runner','tests/bin/tests']:
 p=c/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p)
bins={n:sha(r/n)for n in ['bin/model_runner','tests/bin/tests']};assert bins['tests/bin/tests']==q['binary_sha256']
for n in bins:
 assert sha(c/n)==bins[n]
 z=subprocess.run(['nm',str(c/n)],capture_output=True,text=True,check=True);assert not any(s.split()[-1].startswith('__gcov')for s in z.stdout.splitlines()if s.split())
fixtures=[n for n in base if n.startswith('tests/fixtures/inkling2/')];assert len(fixtures)==254 and all(cur[n]==base[n]for n in fixtures)
k='src/library/model_runner-quantization-integers-kernels.adb';assert cur[k]==base[k]=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
g=json.loads((o/'shaders/generation.json').read_text());assert len(g)==168 and sum(v.get('modified',False)for v in g)==1 and all(v.get('modified',False)or v['before_sha256']==v['sha256']for v in g)
proof=(o/'packed-proof.log').read_text();assert 'suite: passed'in proof and 'GSQ_PIPELINE_BUILT'in proof
exact=json.loads((o/'exact-comparison.json').read_text());bits=json.loads((o/'factor-equivalence.json').read_text());assert exact['status']=='passed'and exact['total_exact_values']==3240 and bits['status']=='passed'and bits['iq3_s_factors']==1572864 and bits['iq3_xxs_aux_cases']==8192 and bits['shader_sha256']==cur['src/shaders/row_product_gsq_reference.comp']
integrity={'focused_cases':81,'unchanged_original_fixtures':254,'protected_kernel_sha256':cur[k],'gcov_runtime_symbols':False,'old_spirv_variants_unchanged':167,'modified_spirv_variants':1,'exact_native_fixture_values':3240,'iq3_s_tested_scale_words':196608,'iq3_s_tested_factor_positions':1572864,'iq3_xxs_aux_field_cases':8192,'host_weight_offsets':[0,1,2,3],'native_fixture_base_mod4':[0],'persistent_tensor_buffer_bytes_added':0,'changes_to_float_fma_or_final_fold':False}
for n,v in [('source-sha256.json',cur),('binary-sha256.json',bins),('integrity.json',integrity)]: (c/n).write_text(json.dumps(v,indent=2)+'\n')
print(json.dumps({'frozen':bins,'changed':[n for n in cur if cur[n]!=base[n]],'integrity':integrity},indent=2))
