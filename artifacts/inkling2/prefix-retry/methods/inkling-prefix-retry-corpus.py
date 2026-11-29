from pathlib import Path
import subprocess,json,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-prefix-retry';c=o/'corpus';c.mkdir(exist_ok=True);exe=o/'before/tests/bin/tests';model='/home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf'
def tokens(s):
 p=c/'token-input.txt';p.write_text(s);z=subprocess.run([str(exe),'tokenize','--model',model,'--prompt-file',str(p)],cwd=r/'tests',capture_output=True,text=True,check=True);return[int(x)for x in z.stdout.strip().strip('[]').split(',')]
base=(r/'artifacts/inkling2/obj/gsq-four-next/corpus/edit-2048.txt').read_text();bt=tokens(base)
def common(a,b):return next((i for i,(x,y)in enumerate(zip(a,b))if x!=y),min(len(a),len(b)))
index=int(len(base)*.86)
for n in range(8):
 while not base[index].isalpha()or not base[index].isascii():index-=1
 text=base[:index]+('z'if base[index]!='z'else'x')+base[index+1:];shared=common(bt,tokens(text));tail=len(bt)-shared
 if 160<=tail<=384:break
 index+=int(len(base)*(.02 if tail>384 else-.02))
else:raise AssertionError((shared,tail))
texts=[base,text];idx=index
for n in range(2):
 idx+=12
 while not text[idx].isascii()or not text[idx].isalpha():idx+=1
 text=text[:idx]+('z'if text[idx]!='z'else'x')+text[idx+1:];texts.append(text)
series=c/'prefix-turns';series.mkdir(exist_ok=True);manifest=[];previous=None
for i,s in enumerate(texts):
 p=series/f'{i+1:02}.txt';p.write_text(s);t=tokens(s);shared=common(previous,t)if previous else 0
 manifest.append(dict(path=str(p.relative_to(r)),tokens=len(t),shared=shared,tail=len(t)-shared,sha256=hashlib.sha256(p.read_bytes()).hexdigest()));previous=t
assert all(0<row['shared']<row['tokens']-96 for row in manifest[1:]),manifest
assert all(manifest[i]['shared']>manifest[1]['shared'] for i in [2,3]),manifest
(c/'manifest.json').write_text(json.dumps({'source':'Existing officially rendered 2K Ada repository prompt; successive single-character edits within the repository excerpt, before the retained tail checkpoints. No model weights or fixtures modified.','files':manifest},indent=2)+'\n');print(json.dumps(manifest),flush=True)
