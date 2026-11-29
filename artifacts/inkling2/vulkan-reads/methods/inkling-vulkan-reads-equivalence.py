from pathlib import Path
import json,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-reads';half_cases=word_cases=footprints=0

def packed(data):return [int.from_bytes(data[i:i+4],'little')for i in range(0,len(data),4)]
def half(words,p):
 bits=words[p//4]>>((p%4)*8)
 if p%4==3:bits|=words[p//4+1]<<8
 return bits&65535

def word(words,p):
 first=words[p//4];shift=(p%4)*8
 return first if shift==0 else((first>>shift)|(words[p//4+1]<<(32-shift)))&0xffffffff

for align in range(4):
 p=4+align
 for length in [2,4]:
  old={ (p+i)//4 for i in range(length)};new={p//4}
  if (length==2 and align==3)or(length==4 and align!=0):new.add(p//4+1)
  assert new==old;footprints+=1
 for v in range(65536):
  data=bytearray.fromhex('a55ac33c9669e7180ff05aa5');data[p:p+2]=v.to_bytes(2,'little');assert half(packed(data),p)==v;half_cases+=1
  for value in [v,v<<16,v|((65535-v)<<16)]:
   data=bytearray.fromhex('a55ac33c9669e7180ff05aa5');data[p:p+4]=value.to_bytes(4,'little');assert word(packed(data),p)==value;word_cases+=1
 for bit in range(32):
  for value in [1<<bit,(0xffffffff^(1<<bit))]:
   data=bytearray.fromhex('a55ac33c9669e7180ff05aa5');data[p:p+4]=value.to_bytes(4,'little');assert word(packed(data),p)==value;word_cases+=1
v={'status':'passed','half_cases':half_cases,'word_cases':word_cases,'alignment_footprints':footprints,'alignments':[0,1,2,3],'read_word_sets_identical':True,'method':'Independent byte-array encoding versus containing-word shifts/merges. Exhaust every16-bit half at every alignment; cover decomposed low/high16-bit word halves, complementary mixed halves and every single-bit basis/complement. Nonzero neighbors guard against unwanted bits. Read-word address sets equal the old byte-wise helpers at all offsets.','shader_sha256':hashlib.sha256((r/'src/shaders/row_product_gsq_reference.comp').read_bytes()).hexdigest()};(o/'read-equivalence.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
