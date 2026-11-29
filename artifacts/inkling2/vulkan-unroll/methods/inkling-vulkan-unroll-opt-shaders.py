from pathlib import Path
import re,struct,subprocess,json,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-unroll-opt/shaders';o.mkdir(exist_ok=True);pairs=[];record=[];compiler=Path('/home/bent/.local/share/claude-scratch/model_runner/glslang/inst/bin/glslang')
for p in sorted((r/'src/library').glob('model_runner-shaders*.ads')):
 for m in re.finditer(r'--  Digest of ([^\n]+) when these.*?\n   ([A-Za-z_0-9]+) : constant Word_Array :=\s*\[([^]]+)\];',p.read_text(),re.S):
  source,name=m[1],m[2]
  if name.lower()=='row_product_gsq_reference_iq3_s':
   baseline=re.search(r'Row_Product_Gsq_Reference_Iq3_S : constant Word_Array :=\s*\[([^]]+)\];',(o.parent/'before/src/library/model_runner-shaders.ads').read_text(),re.S)[1];previous_words=[int(v.strip())for v in baseline.split(',')];before_dot=hashlib.sha256(struct.pack('<'+'I'*len(previous_words),*previous_words)).hexdigest();continue
  words=[int(v.strip())for v in m[3].split(',')];old=struct.pack('<'+'I'*len(words),*words);f=o/(name.lower()+'.spv');f.write_bytes(old);pairs += [source,str(f)];record.append({'name':name,'before_sha256':hashlib.sha256(old).hexdigest(),'sha256':hashlib.sha256(old).hexdigest(),'new':False})
f=o/'row_product_gsq_reference_iq3_s.spv';cmd=[str(compiler),'--target-env','vulkan1.1','-Os','-DPACKED_DOTS','-DPACKED_SIGNS','-DPACKED_READS','-DPACKED_SMALL','-DPACKED_FACTORS','-DFIXED_GSQ_FORMAT=16','-DUNROLL_IQ3_S',str(r/'src/shaders/row_product_gsq_reference.comp'),'-o',str(f)];subprocess.run(cmd,check=True);subprocess.run(['spirv-val','--target-env','vulkan1.1',str(f)],check=True);pairs += ['../src/shaders/row_product_gsq_reference.comp',str(f)];record.append({'name':'Row_Product_GSQ_Reference_IQ3_S','before_sha256':before_dot,'sha256':hashlib.sha256(f.read_bytes()).hexdigest(),'new':False,'modified':True})
assert len(record)==169 and sum(x.get('modified',False)for x in record)==1
subprocess.run([str(r/'tests/bin/tests'),'shader',*pairs,str(r)],cwd=r/'tests',check=True)
(o/'generation.json').write_text(json.dumps(record,indent=2)+'\n');(o/'compiler.json').write_text(json.dumps({'path':str(compiler),'sha256':hashlib.sha256(compiler.read_bytes()).hexdigest(),'version':subprocess.run([str(compiler),'--version'],capture_output=True,text=True,check=True).stdout,'command':cmd},indent=2)+'\n');print('Updated unrolled IQ3_S variant; all 168 other SPIR-V bytes retained.')
