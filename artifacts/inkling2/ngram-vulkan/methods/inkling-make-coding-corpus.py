from pathlib import Path
import subprocess,json,hashlib
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan/corpus';o.mkdir(exist_ok=True);exe=r/'tests/bin/tests';model='/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf'
def native(args):
 z=subprocess.run([str(exe)]+args,cwd=r/'tests',capture_output=True,text=True,check=True);return z.stdout
spec=subprocess.check_output(['git','show','HEAD:src/library/model_runner-lookup.ads'],text=True)
body=subprocess.check_output(['git','show','HEAD:src/library/model_runner-lookup.adb'],text=True)
paths=['src/library/model_runner-lookup.adb','src/library/model_runner-lookup.ads','src/library/model_runner-draft_policy.ads','src/library/model_runner-draft_policy.adb','src/library/model_runner-generation.ads','src/library/model_runner-conversation.ads','src/library/model_runner-tensors.ads','src/library/model_runner-llama.ads']
context=''.join('\n\nFile: '+p+'\n```ada\n'+subprocess.check_output(['git','show','HEAD:'+p],text=True)+'\n```' for p in paths)
(o/'repository-context.txt').write_text(context)
tools=json.dumps([{'type':'function','function':{'name':'read_file','description':'Read a file in the current Ada repository.','parameters':{'type':'object','properties':{'path':{'type':'string'}},'required':['path']}}},{'type':'function','function':{'name':'apply_patch','description':'Apply an Ada source patch in the current repository.','parameters':{'type':'object','properties':{'patch':{'type':'string'}},'required':['patch']}}}])
def render(kind,text):
 args=['render','--model',model,'--no-think','--generation-prompt','--system','You are an Ada 2022 coding assistant. Follow the requested output format. Use the declared tools for repository changes.','--tools',tools]
 if kind=='tool':args+=['--prompt','Read model_runner-lookup.adb and then change Default_Key from 2 to 3 in its specification using apply_patch.','--calls',json.dumps({'name':'read_file','arguments':{'path':'src/library/model_runner-lookup.adb'}}),'--tool',text+'\n\nSpecification to edit:\n'+spec]
 elif kind=='edit':args+=['--prompt','Repository excerpts follow.\n'+text+'\n\nTask: return the complete Ada procedure Propose from Model_Runner.Lookup, preserving its code except searching forward instead of backward, so the oldest matching phrase wins. Return only Ada code, with no explanation.']
 else:args+=['--prompt','Repository excerpts follow.\n'+text+'\n\nTask: explain in plain English how a coding assistant should handle an unexpected failed test after an apparently simple refactor. Give practical reasoning, no code and no copied excerpts.']
 return native(args)
def tokens(text):return len(native(['tokenize','--model',model,'--prompt',text]).strip().replace('[','').replace(']','').split(','))
# Keep the initial scenarios near 2K; larger prefixes are added after the
# algorithms pass these representative repository-derived prompts.
manifest={'source_commit':subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip(),'description':'Repository-derived coding scenarios rendered by the model native template, thinking disabled equally for all modes. Timing prompts, not a verified autonomous-task completion corpus.','files':[]}
for kind in ['tool','edit','prose']:
 low=0;high=min(12_000,len(context));best=None
 while low<=high:
  middle=(low+high)//2;rendered=render(kind,context[:middle]);count=tokens(rendered)
  if count<=2048:best=(rendered,count);low=middle+1
  else:high=middle-1
 assert best,kind
 path=o/(kind+'-2k.txt');path.write_text(best[0]);manifest['files'].append({'path':str(path.relative_to(r)),'kind':kind,'native_tokens':best[1],'sha256':hashlib.sha256(path.read_bytes()).hexdigest()});print(kind,best[1],flush=True)
(o/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
