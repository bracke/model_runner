from pathlib import Path
import re,struct,subprocess,json,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-rows/fixed-shaders';o.mkdir(exist_ok=True);pairs=[];record=[]
pattern=r'--  Digest of ([^\n]+) when these.*?\n   ([A-Za-z_0-9]+) : constant Word_Array :=\s*\[([^]]+)\];'
def packed(m):
 words=[int(v.strip())for v in m[3].split(',')];return struct.pack('<'+'I'*len(words),*words)
base={m[2]:packed(m)for m in re.finditer(pattern,(r/'artifacts/inkling2/obj/gsq-vulkan-rows/before/src/library/model_runner-shaders-attend.ads').read_text(),re.S)}
for p in sorted((r/'src/library').glob('model_runner-shaders*.ads')):
 for m in re.finditer(pattern,p.read_text(),re.S):
  source,name=m[1],m[2]
  if name == 'Attention_Packed_Single':continue
  old=base[name]if name in ['Attention_Packed','Attention_Packed_Subgroups']else packed(m);f=o/(name.lower()+'.spv')
  if name in ['Attention_Packed','Attention_Packed_Subgroups']:
   cmd=['glslangValidator','--target-env','vulkan1.1'if name.endswith('Subgroups')else'vulkan1.0']
   if name.endswith('Subgroups'):cmd+=['-DSUBGROUPS']
   subprocess.run(cmd+[str(r/'src/shaders/attention_packed.comp'),'-o',str(f)],check=True);subprocess.run(['spirv-val',str(f)],check=True)
   assert f.read_bytes()==old,('generic shader bytes changed',name)
  else:f.write_bytes(old)
  pairs += [source,str(f)];record.append({'name':name,'before_sha256':hashlib.sha256(old).hexdigest(),'sha256':hashlib.sha256(f.read_bytes()).hexdigest(),'new':False})
f=o/'attention_packed_single.spv';subprocess.run(['glslangValidator','--target-env','vulkan1.1','-DSUBGROUPS','-DROW_ROOM=1',str(r/'src/shaders/attention_packed.comp'),'-o',str(f)],check=True);subprocess.run(['spirv-val',str(f)],check=True);pairs += ['../src/shaders/attention_packed.comp',str(f)];record.append({'name':'Attention_Packed_Single','before_sha256':None,'sha256':hashlib.sha256(f.read_bytes()).hexdigest(),'new':True})
assert len(record)==163 and sum(x['new']for x in record)==1
subprocess.run([str(r/'tests/bin/tests'),'shader',*pairs,str(r)],cwd=r/'tests',check=True)
(o/'generation.json').write_text(json.dumps(record,indent=2)+'\n');print('All162originalSPIR-V variants unchanged; added one fixed single-row compilation.')
