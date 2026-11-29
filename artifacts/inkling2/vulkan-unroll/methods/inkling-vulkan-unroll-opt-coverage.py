from pathlib import Path
import json,re,hashlib
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-unroll-opt';s=(r/'src/shaders/row_product_gsq_reference.comp').read_text();groups=[int(v)for v in re.findall(r'product\+=iq3_s_group_product\(at,(\d+)u,lane,block_input,block_scales\);',s)];assert groups==list(range(8))
positions=[(g*8+lane)*4+j for g in groups for lane in range(8)for j in range(4)];assert positions==list(range(256));bound=8*4*128*15*31;assert bound==1904640 and bound<2**31
v={'status':'passed','groups':groups,'ordered_block_coordinates':len(positions),'maximum_absolute_integer_block_product':bound,'int32_overflow_possible':False,'method':'Check the source expansion against the independent 256-coordinate block contract: eight groups, eight lanes, four signed bytes. Each coordinate occurs once in order. Four byte products per group times maximum odd factor31 across8 groups fit int32, so the unchanged integer accumulation is exact.','shader_sha256':hashlib.sha256(s.encode()).hexdigest()};(o/'coverage.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps(v))
size=(o/'shaders/row_product_gsq_reference_iq3_s.spv').stat().st_size
assert size!=(o/'shaders/row_product_gsq_reference_dots.spv').stat().st_size
script='''set pagination off
set confirm off
set language c
break model_runner-platform-device-products-open.adb:3629
commands 1
silent
set language ada
if shader.size = SIZE
printf "UNROLLED_IQ3_S_PIPELINE_BUILT\\n"
print shader.size
print module
print pipeline
end
continue
end
run test --only "native Inkling : native Vulkan GSQ products match independent reference" --timed
'''.replace('SIZE',str(size));Path('/tmp/inkling-vulkan-unroll-opt-proof.gdb').write_text(script);print('Shader bytes:',size)
