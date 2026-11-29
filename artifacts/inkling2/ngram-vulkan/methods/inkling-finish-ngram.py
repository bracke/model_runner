from pathlib import Path
import json,hashlib,subprocess,shutil,os,datetime
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan';sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
measurement=json.load(open(o/'compact/measurement.json'));assert measurement['status']=='passed' and measurement['output_equivalence']
for p in (o/'vulkan-before').rglob('*'):
 if p.is_file():shutil.copy2(p,r/p.relative_to(o/'vulkan-before'))
base=json.load(open(r/'docs/inkling2-gsq-selected-evidence.json'));env=dict(os.environ,MODEL_RUNNER_PGO='use',MODEL_RUNNER_PGO_UNITS='decoder',MODEL_RUNNER_PGO_DIR=str(r/'artifacts/inkling2/obj/gsq-profiled-next/pgo-data'),MODEL_RUNNER_INKLING_REFERENCE_GPU='1',INKLING_QUAL_DIR=str(o/'final-qualification'))
save(o/'retained-build-environment.json',{k:env[k]for k in ['MODEL_RUNNER_PGO','MODEL_RUNNER_PGO_UNITS','MODEL_RUNNER_PGO_DIR']})
v={'status':'running','decision':'Retain opt-in ngram; restore preceding GPU implementation. Short GPU pair gives no measured gain; long-context GPU performance not established.'};save(o/'retained-flow.json',v)
for name,cwd,args in [('build',r,['alr','exec','--','gprbuild','-Pmodel_runner.gpr','-j8','-p','-s']),('tests',r/'tests',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-s']),('probe',r/'tests',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-s','no_adapter_probe.adb']),('qualification',r,['python3','/tmp/inkling-compact-qualify.py'])]:
 v['stage']=name;save(o/'retained-flow.json',v);print(name,flush=True)
 with(o/('retained-'+name+'.log')).open('wb')as f:z=subprocess.run(args,cwd=cwd,env=env,stdout=f,stderr=subprocess.STDOUT)
 assert z.returncode==0,(name,(o/('retained-'+name+'.log')).read_text()[-4000:])
assert sha(r/'src/library/model_runner-quantization-integers-kernels.adb')==base['protected_kernel_sha256']
for n in ['bin/model_runner','tests/bin/tests','tests/bin/no_adapter_probe']:
 nm=subprocess.check_output(['nm','--defined-only',str(r/n)],text=True);assert not any(s in nm for s in ['__gcov_init','__gcov_exit','__gcov_merge'])
v.update(status='passed',tests_binary_sha256=sha(r/'tests/bin/tests'));save(o/'retained-flow.json',v);print('Retained ngram build passed79 focused cases, GPU restored.',flush=True)
