from pathlib import Path
import re,json,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-resident'
s=(r/'src/shaders/row_product_gsq_reference.comp').read_text();total=0
for name,count in [('IQ3XXS_GRID',256),('IQ3S_GRID',512)]:
 section=re.search(r'const uint '+name+r'\[.*?\] = uint\[.*?\]\((.*?)\);',s,re.S)[1]
 words=[int(v,16)for v in re.findall(r'0x([0-9A-Fa-f]+)u',section)];assert len(words)==count
 assert all(0 < ((w>>(8*j))&255) < 128 for w in words for j in range(4))
 for grid in words:
  for signs in range(256):
   for shift in [0,4]:
    selected=(signs>>shift)&15
    mask=sum((255 if (selected>>j)&1 else 0)<<(8*j) for j in range(4))
    packed=((grid^mask)+(mask&0x01010101))&0xffffffff
    got=[((packed>>(8*j))&255)- (256 if ((packed>>(8*j))&128) else 0)for j in range(4)]
    expected=[(-1 if (signs>>(shift+j))&1 else 1)*((grid>>(8*j))&255)for j in range(4)]
    assert got==expected,(name,grid,signs,shift,got,expected)
    total+=1
v={'status':'passed','scope':'Every grid word in both independent GGML-derived tables, all 256 sign masks, both four-byte halves. Compare scalar sign application with packed two-complement construction; original GPU integer products/FMA/folds unchanged.','quad_cases':total,'weight_cases':total*4,'shader_sha256':hashlib.sha256((r/'src/shaders/row_product_gsq_reference.comp').read_bytes()).hexdigest()}
(o/'grid-word-equivalence.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
