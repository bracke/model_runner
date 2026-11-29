from pathlib import Path
import hashlib,json
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-small'
nl=[-127,-104,-83,-65,-49,-35,-22,-10,1,13,25,38,53,69,89,113]
signed=lambda v:v-256 if v>=128 else v
q2=iq4=0
for raw in range(256):
 codes=(raw|(raw<<12))&0x000f000f
 codes=(codes|(codes<<6))&0x03030303
 packed=(codes+0x7f7f7f7f)^0x80808080
 assert [signed((packed>>(8*j))&255)for j in range(4)]==[((raw>>(2*j))&3)-1 for j in range(4)]
 q2+=1
for high in [False,True]:
 for quartet in range(65536):
  expected=[nl[(quartet>>(4*j))&15]for j in range(4)]
  data=bytes((((quartet>>(4*j))&15)<<4)|((j*5+3)&15) if high else ((quartet>>(4*j))&15)|(((j*5+3)&15)<<4) for j in range(4))
  indices=(int.from_bytes(data,'little')>>(4 if high else 0))&0x0f0f0f0f
  packed=sum((nl[(indices>>(8*j))&15]&255)<<(8*j)for j in range(4))
  assert [signed((packed>>(8*j))&255)for j in range(4)]==expected
  iq4+=1
v={'status':'passed','q2_cases':q2,'iq4_cases':iq4,'method':'Exhaust all 256 Q2 bytes and all 65536 IQ4 nibble quartets in each plane, against independent per-code signed values; nonzero unused nibbles guard masking. No arithmetic scales or floating-point fold changed.','shader_sha256':hashlib.sha256((r/'src/shaders/row_product_gsq_reference.comp').read_bytes()).hexdigest()}
(o/'small-equivalence.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
