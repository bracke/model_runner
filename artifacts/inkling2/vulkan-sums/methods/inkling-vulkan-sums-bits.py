from pathlib import Path
import json
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-sums';cases=0
baseline=[((i*331+17)%4096)-2048 for i in range(16)]
for position in range(16):
 for value in range(-2048,2048):
  values=baseline.copy();values[position]=value;words=[0]*6
  for i,v in enumerate(values):
   bit=i*12;word=bit//32;shift=bit%32;bits=v&4095;words[word]=(words[word]|(bits<<shift))&0xffffffff
   if shift>20:words[word+1]|=bits>>(32-shift)
  oracle=sum((v&4095)<<(i*12)for i,v in enumerate(values));assert words==[(oracle>>(i*32))&0xffffffff for i in range(6)]
  for i,v in enumerate(values):
   bit=i*12;word=bit//32;shift=bit%32;bits=words[word]>>shift
   if shift>20:bits|=(words[word+1]<<(32-shift))&0xffffffff
   bits&=4095;decoded=bits-4096 if bits&2048 else bits;assert decoded==v
  cases+=1
v={'status':'passed','position_value_cases':cases,'decoded_values':cases*16,'domain':'All signed 12-bit values in every half-block position; mixed other positions, all word-crossing offsets. Packed words match an independent arbitrary-precision bitstream oracle; extracted signed values equal input.','actual_half_sum_bounds':[-128*16,127*16],'metadata_words_used':6,'existing_duplicate_scale_words_available':7,'extra_buffer_bytes':0};(o/'compact-bits.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
