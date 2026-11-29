from pathlib import Path
import subprocess,json,hashlib
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan';c=o/'corpus';exe=r/'tests/bin/tests';model='/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf'
def native(args):return subprocess.run([str(exe)]+args,cwd=r/'tests',capture_output=True,text=True,check=True).stdout
def tokens(text):
 p=c/'tokenize-input.txt';p.write_text(text);return [int(x)for x in native(['tokenize','--model',model,'--prompt-file',str(p)]).strip().strip('[]').split(',')]
context=(c/'repository-context.txt').read_text()
def render(text,task):
 p=c/'render-input.txt';p.write_text('Repository excerpts follow.\n'+text+'\n\nTask: '+task)
 return native(['render','--model',model,'--no-think','--generation-prompt','--system','You are an Ada 2022 coding assistant. Follow the requested output format. Use the declared tools for repository changes.','--prompt-file',str(p)])
task='return the complete Ada procedure Propose from Model_Runner.Lookup, preserving its code except searching forward instead of backward, so the oldest matching phrase wins. Return only Ada code, with no explanation.'
manifest={'source_commit':subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip(),'description':'Long repository-derived Ada edit prompts, rendered and counted by the native model template/tokenizer. Same task and nested source context at each depth. Timing cases, not verified completed coding tasks.','files':[]};turns=o/'coding-long-turns';turns.mkdir(exist_ok=True)
for i,target in enumerate([16384,32768]):
 low=0;high=len(context);best=None
 while low<=high:
  middle=(low+high)//2;s=render(context[:middle],task);n=len(tokens(s))
  if n<=target:best=(s,n);low=middle+1
  else:high=middle-1
 assert best and target-4<=best[1]<=target
 p=c/f'edit-{target}.txt';p.write_text(best[0]);manifest['files'].append({'path':str(p.relative_to(r)),'kind':'edit','native_tokens':best[1],'sha256':hashlib.sha256(p.read_bytes()).hexdigest()})
 for mode in range(4):(turns/f'{i*4+mode+1:02}-edit-{target}.txt').write_text(best[0])
 print(target,best[1],flush=True)
a=tokens((c/'edit-16384.txt').read_text());b=tokens((c/'edit-32768.txt').read_text());prefix=next((i for i,(x,y)in enumerate(zip(a,b))if x!=y),min(len(a),len(b)))
manifest['common_native_token_prefix']=prefix;(c/'long-manifest.json').write_text(json.dumps(manifest,indent=2)+'\n');print('Shared prefix',prefix,flush=True)
