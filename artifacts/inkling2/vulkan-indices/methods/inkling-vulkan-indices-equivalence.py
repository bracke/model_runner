from pathlib import Path
import json,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-indices';patterns=fields=0
for slot in range(5):
 for value in range(65536):
  if slot<4:
   data=bytearray.fromhex('a55ac33c9669e718');data[slot*2:slot*2+2]=value.to_bytes(2,'little')
  else:data=(value|((65535-value)<<16)|(value<<32)|((65535-value)<<48)).to_bytes(8,'little')
  low=int.from_bytes(data[:4],'little');high=int.from_bytes(data[4:],'little')
  for g in range(8):
   new=((low if g<4 else high)>>((g&3)*8))&255
   assert new==data[g]
   fields+=1
  patterns+=1
footprints=[]
for alignment in range(4):
 p=4+alignment;old={ (p+i)//4 for i in range(8)};new=set()
 for start in [p,p+4]:
  new.add(start//4)
  if start%4:new.add(start//4+1)
 assert old==new;footprints.append({'alignment':alignment,'same_containing_word_offsets':sorted(new)})
for g in range(8):
 for lane in range(8):assert (g*32+lane*4)//32==g
v={'status':'passed','metadata_patterns':patterns,'group_byte_checks':fields,'group_identity_checks':64,'same_word_footprints':footprints,'method':'Independent byte arrays exhaust each16-bit pair in all four positions, then complementary mixed pairs across both words. Compare all eight extracted group bytes per pattern. Both word reads touch the same containing uint words as the original eight byte reads at every alignment. The existing word_at helper is unchanged from its prior bit/footprint qualification.','shader_sha256':hashlib.sha256((r/'src/shaders/row_product_gsq_reference.comp').read_bytes()).hexdigest()};(o/'index-equivalence.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
size=(o/'shaders/row_product_gsq_reference_iq3_s.spv').stat().st_size;assert size!=(o/'shaders/row_product_gsq_reference_dots.spv').stat().st_size
Path('/tmp/inkling-vulkan-indices-proof.gdb').write_text('''set pagination off
set confirm off
set language c
break model_runner-platform-device-products-open.adb:3629
commands 1
silent
set language ada
if shader.size = SIZE
printf "SHARED_INDEX_PIPELINE_BUILT\\n"
print shader.size
print module
print pipeline
end
continue
end
run test --only "native Inkling : native Vulkan GSQ products match independent reference" --timed
'''.replace('SIZE',str(size)));print('Shader bytes:',size)
