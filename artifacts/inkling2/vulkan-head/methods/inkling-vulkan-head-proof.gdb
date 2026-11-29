set pagination off
set confirm off
set language c
break *model_runner__backend__device__attend_packed
commands 1
silent
set language ada
if positions = 128 and head_size = 128
printf "FIXED_HEAD_ATTENTION_CALL\n"
print positions
print head_size
print value_size
print relative_at
print model_runner.backend.device.engine.packed_head_128
print model_runner.backend.device.engine.packed_head_128_line
print model_runner.backend.device.engine.packed_line
end
continue
end
run test --only "native Inkling : optional native Vulkan Q4T relative attention and metadata bounds" --timed
