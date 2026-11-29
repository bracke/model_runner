from pathlib import Path
import hashlib,json,shutil,sys
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/iq3-fused-down';arm=sys.argv[1];p=o/arm
assert not p.exists();p.mkdir()
h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
base=json.loads((r/'artifacts/inkling2/score-tiles/control/source-sha256.json').read_text())
source={f:h(r/f)for f in base}
assert source['src/library/model_runner-quantization-integers-kernels.adb']=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
for f in ['bin/model_runner','tests/bin/tests']:
 target=p/f;target.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/f,target)
shutil.copytree(r/'artifacts/inkling2/obj/score-tiles/control/resources',p/'resources')
(p/'source-sha256.json').write_text(json.dumps(source,indent=2)+'\n')
(p/'binary-sha256.json').write_text(json.dumps({f:h(p/f)for f in ['bin/model_runner','tests/bin/tests']},indent=2)+'\n')
print(arm,'source changes since preceding build:',[f for f in source if source[f]!=base[f]])
if arm=='candidate':
 control=json.loads((o/'control/source-sha256.json').read_text())
 changed=[f for f in source if source[f]!=control[f]]
 assert changed==['src/library/model_runner-llama-mixture_batch_body.adb'],changed
 print('Only production mixture batch body differs between timed arms.')
