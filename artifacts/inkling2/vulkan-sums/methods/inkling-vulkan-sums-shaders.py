from pathlib import Path
import re,struct,subprocess,json,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-sums/shaders';o.mkdir(exist_ok=True);pairs=[];record=[];compiler='/home/bent/.local/share/claude-scratch/model_runner/glslang/inst/bin/glslang'
new={'Round_Reference_Sums':('round_reference.comp',['CACHE_SUMS'],'glslangValidator'),'Row_Product_Super_Reference_Sums':('row_product_reference.comp',['CACHE_SUMS'],compiler),'Row_Product_Super_Reference_Batch_Sums':('row_product_reference.comp',['CACHE_SUMS','QUERY_TILE=4'],compiler)}
for p in sorted((r/'src/library').glob('model_runner-shaders*.ads')):
 for m in re.finditer(r'--  Digest of ([^\n]+) when these.*?\n   ([A-Za-z_0-9]+) : constant Word_Array :=\s*\[([^]]+)\];',p.read_text(),re.S):
  source,name=m[1],m[2]
  if name in new:continue
  words=[int(v.strip())for v in m[3].split(',')];data=struct.pack('<'+'I'*len(words),*words);f=o/(name.lower()+'.spv');f.write_bytes(data);pairs += [source,str(f)];record.append({'name':name,'before_sha256':hashlib.sha256(data).hexdigest(),'sha256':hashlib.sha256(data).hexdigest(),'new':False})
for name,(source,defs,tool)in new.items():
 f=o/(name.lower()+'.spv');cmd=[tool,'--target-env','vulkan1.1']+['-D'+v for v in defs]+[str(r/'src/shaders'/source),'-o',str(f)];subprocess.run(cmd,check=True);subprocess.run(['spirv-val','--target-env','vulkan1.1',str(f)],check=True);pairs += ['../src/shaders/'+source,str(f)];record.append({'name':name,'before_sha256':None,'sha256':hashlib.sha256(f.read_bytes()).hexdigest(),'new':True,'command':cmd})
assert len(record)==167 and sum(x['new']for x in record)==3
subprocess.run([str(r/'tests/bin/tests'),'shader',*pairs,str(r)],cwd=r/'tests',check=True);(o/'generation.json').write_text(json.dumps(record,indent=2)+'\n');print('Added three cached-sum variants; all164originalSPIR-V variants retained byte-for-byte.')
