from pathlib import Path
import json,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-factors';words=factors=aux_cases=0
for half in range(65536):
 for word in [half,half<<16,half|((65535-half)<<16)]:
  data=word.to_bytes(4,'little')
  for g in range(8):
   old=((data[g//2]>>((g%2)*4))&15)*2+1
   new=((word>>(4*g))&15)*2+1
   assert old==new
   factors+=1
  words+=1
for scale in range(16):
 for lane in range(4):
  for signs in range(128):
   word=(scale<<28)|(signs<<(lane*7));data=word.to_bytes(4,'little');independent=sum(v<<(8*i)for i,v in enumerate(data))
   assert word>>28==scale==independent>>28
   old_signs=(independent>>(7*lane))&127;new_signs=(word>>(7*lane))&127
   assert old_signs==new_signs==signs
   assert (old_signs.bit_count()&1)==(new_signs.bit_count()&1)
   aux_cases+=1
footprints=[]
for alignment in range(4):
 p=4+alignment;old=sorted({(p+g//2)//4 for g in range(8)});new=[p//4]+([p//4+1]if alignment else[])
 assert old==new
 footprints.append({'alignment':alignment,'old_word_offsets':old,'new_word_offsets':new})
v={'status':'passed','iq3_s_words':words,'iq3_s_factors':factors,'iq3_xxs_aux_cases':aux_cases,'same_containing_word_sets':footprints,'method':'Independent byte-wise scale nibbles versus one packed word at every subgroup. Exhaust decomposed 16-bit halves and complementary mixed halves; exhaust all auxiliary scale/sign fields and parity for each sign lane. The shared auxiliary word is otherwise passed unchanged. All four scale-word alignments touch exactly the original containing uint words.','shader_sha256':hashlib.sha256((r/'src/shaders/row_product_gsq_reference.comp').read_bytes()).hexdigest()}
(o/'factor-equivalence.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
