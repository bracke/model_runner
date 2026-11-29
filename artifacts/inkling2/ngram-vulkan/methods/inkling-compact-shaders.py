from pathlib import Path
import re,struct,subprocess,json,hashlib
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan/compact-shaders';o.mkdir(exist_ok=True);pairs=[];record=[]
for p in sorted((r/'src/library').glob('model_runner-shaders*.ads')):
 for m in re.finditer(r'--  Digest of ([^\n]+) when these.*?\n   ([A-Za-z_0-9]+) : constant Word_Array :=\s*\[([^]]+)\];',p.read_text(),re.S):
  source,name=m[1],m[2];words=[int(v.strip())for v in m[3].split(',')];old=struct.pack('<'+'I'*len(words),*words);f=o/(name.lower()+'.spv');changed=name in ['Attention_Packed','Attention_Packed_Subgroups']
  if changed:
   cmd=['glslangValidator','--target-env','vulkan1.1' if name.endswith('Subgroups') else 'vulkan1.0']
   if name.endswith('Subgroups'):cmd+=['-DSUBGROUPS']
   subprocess.run(cmd+[str(r/'src/shaders/attention_packed.comp'),'-o',str(f)],check=True)
   subprocess.run(['spirv-val',str(f)],check=True)
  else:f.write_bytes(old)
  pairs += [source,str(f)];record.append({'name':name,'before_sha256':hashlib.sha256(old).hexdigest(),'sha256':hashlib.sha256(f.read_bytes()).hexdigest(),'recompiled':changed})
assert sum(x['recompiled']for x in record)==2
subprocess.run([str(r/'tests/bin/tests'),'shader',*pairs,str(r)],cwd=r/'tests',check=True)
(o/'generation.json').write_text(json.dumps(record,indent=2)+'\n');print('Recompiled only packed attention and subgroup variant',flush=True)
