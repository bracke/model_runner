from pathlib import Path
import json,hashlib,subprocess,shutil
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/dspark-probe-restored';d=o/'restored';d.mkdir(exist_ok=True)
read=lambda p:json.loads(p.read_text());h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n')
base=read(o/'original-source-sha256.json');source={p:h(r/p)for p in base};changed=[p for p in base if source[p]!=base[p]]
assert sorted(changed)==sorted(['src/library/model_runner-generation.adb','tests/src/tests-inkling_cases.adb']),changed
assert source['src/library/model_runner-quantization-integers-kernels.adb']=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
for f in ['bin/model_runner','tests/bin/tests']:
 p=d/f;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/f,p)
shutil.copytree(r/'artifacts/inkling2/obj/pgo-current/use/resources',d/'resources',dirs_exist_ok=True)
save(d/'source-sha256.json',source);save(d/'binary-sha256.json',{p:h(r/p)for p in ['bin/model_runner','tests/bin/tests']})
flags={u:[s[2:]for s in(r/('obj/release/model_runner-'+u+'.ali')).read_text().splitlines()if s.startswith('A ')]for u in ['llama','backend-cpu']}
assert all(any('-fprofile-use='in f for f in flags[u])for u in flags)
save(d/'compiled-switches.json',flags)
nm=subprocess.run(['nm',str(r/'bin/model_runner')],capture_output=True,text=True,check=True)
assert not any(s.split()[-1].startswith('__gcov')for s in nm.stdout.splitlines())
print('Only generation policy and its tests changed; PGO use retained, no training counters.')
