set pagination off
set confirm off
set language c
break *model_runner__backend__device__attend_packed
commands 1
silent
set language ada
printf "FIXED_ROW_PIPELINE_HANDLES\n"
print positions
print group_size
print relative_at
print model_runner.backend.device.engine.packed_single
print model_runner.backend.device.engine.packed_single_line
print model_runner.backend.device.engine.packed_line
print model_runner.backend.device.engine.plain_packing
continue
end
run test --only "native Inkling : optional native Vulkan Q4T relative attention and metadata bounds" --timed
