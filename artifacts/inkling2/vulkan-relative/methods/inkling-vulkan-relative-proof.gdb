set pagination off
set confirm off
set language c
break *model_runner__backend__device__attend_packed
commands 1
silent
set language ada
if positions = 128 and head_size = 128
printf "CACHED_RELATIVE_CALL\n"
print positions
print head_size
print value_size
print relative_at
set $cache := model_runner.backend.device.engine.cache_at
set $offset := relative_at
set language c
x/4uw ((char *)$cache + 4 * $offset)
set language ada
print model_runner.backend.device.engine.packed_head_128
print model_runner.backend.device.engine.packed_head_128_line
print model_runner.backend.device.engine.packed_line
end
continue
end
run test --only "native Inkling : optional native Vulkan Q4T relative attention and metadata bounds" --timed
