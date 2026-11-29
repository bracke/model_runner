from pathlib import Path
import subprocess,json,hashlib
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-four-next';c=o/'corpus';c.mkdir(exist_ok=True);exe=o/'before/tests/bin/tests';model='/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf';context=(r/'artifacts/inkling2/ngram-vulkan/corpus/repository-context.txt').read_text()
def native(args):return subprocess.run([str(exe)]+args,cwd=r/'tests',capture_output=True,text=True,check=True).stdout
def tokens(s):
 p=c/'input.txt';p.write_text(s);return [int(x)for x in native(['tokenize','--model',model,'--prompt-file',str(p)]).strip().strip('[]').split(',')]
def render(text):
 p=c/'user.txt';p.write_text('Repository excerpts follow.\n'+text+'\n\nTask: return the complete Ada procedure Propose from Model_Runner.Lookup, preserving its code except searching forward instead of backward, so the oldest matching phrase wins. Return only Ada code, with no explanation.')
 return native(['render','--model',model,'--no-think','--generation-prompt','--system','You are an Ada 2022 coding assistant. Follow the requested output format. Use the declared tools for repository changes.','--prompt-file',str(p)])
files=[]
for target in [2048,4096]:
 lo=0;hi=len(context);best=None
 while lo<=hi:
  mid=(lo+hi)//2;s=render(context[:mid]);count=len(tokens(s))
  if count<=target:best=(s,count);lo=mid+1
  else:hi=mid-1
 assert best and target-4<=best[1]<=target
 p=c/f'edit-{target}.txt';p.write_text(best[0]);files.append({'path':str(p.relative_to(r)),'tokens':best[1],'sha256':hashlib.sha256(p.read_bytes()).hexdigest()});print(target,best[1],flush=True)
a=tokens((c/'edit-2048.txt').read_text());b=tokens((c/'edit-4096.txt').read_text());shared=next((i for i,(x,y)in enumerate(zip(a,b))if x!=y),min(len(a),len(b)))
(c/'manifest.json').write_text(json.dumps({'files':files,'common_tokens':shared,'divergence_from_first_end':len(a)-shared,'source_commit':'b1688ea95e23055115faa6595dbd7bcd16edab21'},indent=2)+'\n')
training=o/'training-turns';training.mkdir(exist_ok=True)
source=[c/'edit-2048.txt',c/'edit-4096.txt',r/'artifacts/inkling2/ngram-vulkan/corpus/tool-2k.txt']
for i,p in enumerate(source):
 for mode in range(4):(training/f'{4*i+mode+1:02}.txt').write_bytes(p.read_bytes())
print('Nested corpus shared',shared,'tokens; training includes plain/DSpark/ngram on edit and tool inputs.')
