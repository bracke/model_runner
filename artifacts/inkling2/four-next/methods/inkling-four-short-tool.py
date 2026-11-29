from pathlib import Path
import subprocess,json,hashlib
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-four-next';exe=o/'before/tests/bin/tests';model='/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf'
body=subprocess.check_output(['git','show','b1688ea95e23055115faa6595dbd7bcd16edab21:src/library/model_runner-lookup.adb'],text=True)
spec=subprocess.check_output(['git','show','b1688ea95e23055115faa6595dbd7bcd16edab21:src/library/model_runner-lookup.ads'],text=True)
tools=json.dumps([{'type':'function','function':{'name':'read_file','description':'Read an Ada repository file.','parameters':{'type':'object','properties':{'path':{'type':'string'}},'required':['path']}}},{'type':'function','function':{'name':'apply_patch','description':'Apply an Ada source patch.','parameters':{'type':'object','properties':{'patch':{'type':'string'}},'required':['patch']}}}])
text=body[:1200]+'\nSpecification excerpt:\n'+spec[:1200]
z=subprocess.run([str(exe),'render','--model',model,'--no-think','--generation-prompt','--system','You are an Ada 2022 coding assistant. Use the declared tools for repository changes.','--tools',tools,'--prompt','Read model_runner-lookup.adb and change Default_Key from 2 to 3 in its specification using apply_patch.','--calls',json.dumps({'name':'read_file','arguments':{'path':'src/library/model_runner-lookup.adb'}}),'--tool',text],cwd=r/'tests',capture_output=True,text=True,check=True)
p=o/'corpus/tool-compact.txt';p.write_text(z.stdout)
v=subprocess.run([str(exe),'tokenize','--model',model,'--prompt-file',str(p)],cwd=r/'tests',capture_output=True,text=True,check=True);count=len(v.stdout.strip().strip('[]').split(','));assert count<1500
for i in range(9,13):(o/'training-turns'/f'{i:02}.txt').write_bytes(p.read_bytes())
(o/'corpus/tool-training-manifest.json').write_text(json.dumps({'tokens':count,'sha256':hashlib.sha256(p.read_bytes()).hexdigest(),'path':str(p.relative_to(r)),'reason':'Shorten the future tool-training input after atomic profile instrumentation proved costly. Completed2K and active4K edit cases remain unchanged; this is training, not throughput evidence.'},indent=2)+'\n');print('Future tool profile prompt:',count,'native tokens; edits unchanged.')
