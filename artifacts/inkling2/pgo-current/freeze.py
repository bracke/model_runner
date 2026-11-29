from pathlib import Path
import json,hashlib,shutil,subprocess,sys
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/pgo-current';phase=sys.argv[1];p=o/phase
read=lambda p:json.loads(p.read_text());h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
source=read(o/'source-sha256.json');assert all(h(r/f)==v for f,v in source.items())
for f in ['bin/model_runner','tests/bin/tests']:
 t=p/f;t.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/f,t)
shutil.copytree(r/'artifacts/inkling2/obj/iq3-fused-down/candidate/resources',p/'resources',dirs_exist_ok=True)
(p/'source-sha256.json').write_text(json.dumps(source,indent=2)+'\n')
(p/'binary-sha256.json').write_text(json.dumps({f:h(p/f)for f in ['bin/model_runner','tests/bin/tests']},indent=2)+'\n')
flags={u:[s[2:]for s in(r/('obj/release/model_runner-'+u+'.ali')).read_text().splitlines()if s.startswith('A ')]for u in ['llama','backend-cpu','kernels','quantization-integers']}
marker='-fprofile-generate='if phase=='generate'else'-fprofile-use='
assert all(any(marker in s for s in flags[u])for u in ['llama','backend-cpu'])
assert not any('fprofile-'in s for u in ['kernels','quantization-integers']for s in flags[u])
(p/'compiled-switches.json').write_text(json.dumps(flags,indent=2)+'\n')
nm=subprocess.run(['nm','--defined-only',str(r/'bin/model_runner')],capture_output=True,text=True,check=True)
markers=[s.split()[-1]for s in nm.stdout.splitlines()if s.split()[-1].startswith('__gcov')]
assert bool(markers)==(phase=='generate')
(p/'instrumentation.json').write_text(json.dumps({'gcov_instrumentation_present':bool(markers),'gcov_symbol_count':len(markers)},indent=2)+'\n')
print(phase,'verified unchanged source, expected compiler flags, and instrumentation=',bool(markers))
