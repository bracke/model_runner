from pathlib import Path
import subprocess,os,json,hashlib
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan';env=dict(os.environ,**json.load(open(o/'retained-build-environment.json')),INKLING_QUAL_DIR=str(o/'observer-qualification'),MODEL_RUNNER_INKLING_REFERENCE_GPU='1')
for name,args,cwd in [('comparison-build',['alr','exec','--','gprbuild','-Ptests.gpr','-j8','-p','-s'],r/'tests'),('comparison-qualification',['python3','/tmp/inkling-compact-qualify.py'],r),('long-corpus',['python3','/tmp/inkling-make-long-corpus.py'],r)]:
 print(name,flush=True)
 with(o/(name+'.log')).open('wb')as f:z=subprocess.run(args,cwd=cwd,env=env,stdout=f,stderr=subprocess.STDOUT)
 assert z.returncode==0,(name,(o/(name+'.log')).read_text()[-5000:])
print('Comparison progress tool and long prompts ready.',flush=True)
