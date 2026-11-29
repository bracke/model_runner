from pathlib import Path
import re,struct,subprocess,json,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-relative/shaders';o.mkdir(exist_ok=True);pairs=[];record=[];compiler=Path('/home/bent/.local/share/claude-scratch/model_runner/glslang/inst/bin/glslang')
for p in sorted((r/'src/library').glob('model_runner-shaders*.ads')):
 for m in re.finditer(r'--  Digest of ([^\n]+) when these.*?\n   ([A-Za-z_0-9]+) : constant Word_Array :=\s*\[([^]]+)\];',p.read_text(),re.S):
  source,name=m[1],m[2]
  if name=='Attention_Packed_Head_128':
   baseline=re.search(r'Attention_Packed_Head_128 : constant Word_Array :=\s*\[([^]]+)\];',(o.parent/'before/src/library/model_runner-shaders-attend.ads').read_text(),re.S)[1];words_before=[int(v.strip())for v in baseline.split(',')];changed_before=hashlib.sha256(struct.pack('<'+'I'*len(words_before),*words_before)).hexdigest();continue
  words=[int(v.strip())for v in m[3].split(',')];old=struct.pack('<'+'I'*len(words),*words);f=o/(name.lower()+'.spv');f.write_bytes(old);pairs += [source,str(f)];record.append({'name':name,'before_sha256':hashlib.sha256(old).hexdigest(),'sha256':hashlib.sha256(old).hexdigest(),'new':False})
f=o/'attention_packed_head_128.spv';cmd=[str(compiler),'--target-env','vulkan1.1','-DSUBGROUPS','-DHEAD_ROOM=128','-DRELATIVE_ONLY','-DCACHE_RELATIVE=16',str(r/'src/shaders/attention_packed.comp'),'-o',str(f)];subprocess.run(cmd,check=True);subprocess.run(['spirv-val','--target-env','vulkan1.1',str(f)],check=True);pairs += ['../src/shaders/attention_packed.comp',str(f)];record.append({'name':'Attention_Packed_Head_128','before_sha256':changed_before,'sha256':hashlib.sha256(f.read_bytes()).hexdigest(),'new':False,'modified':True})
assert len(record)==165 and sum(x.get('modified',False)for x in record)==1
subprocess.run([str(r/'tests/bin/tests'),'shader',*pairs,str(r)],cwd=r/'tests',check=True)
(o/'generation.json').write_text(json.dumps(record,indent=2)+'\n');(o/'compiler.json').write_text(json.dumps({'path':str(compiler),'sha256':hashlib.sha256(compiler.read_bytes()).hexdigest(),'version':subprocess.run([str(compiler),'--version'],capture_output=True,text=True,check=True).stdout,'command':cmd},indent=2)+'\n');print('Updated relative-coefficient cache variant; all164other SPIR-V bytes retained.')
