set pagination off
set confirm off
set language c
break model_runner-platform-device-products-open.adb:2616
commands 1
silent
set language ada
printf "FULL_SUBGROUP_PIPELINE_REQUEST\n"
print pin.required
print request.stage.flags
print request.stage.next
print on.full_subgroup_least
print on.full_subgroup_most
continue
end
set language c
break *model_runner__backend__device__attend_packed
commands 2
silent
set language ada
if positions = 128 and head_size = 128
printf "FALLBACK_ATTENTION_CALL\n"
print positions
print head_size
print value_size
print relative_at
print model_runner.backend.device.engine.packed_wave_128
print model_runner.backend.device.engine.packed_wave_128_line
print model_runner.backend.device.engine.packed_head_128_line
end
continue
end
set language c
break model_runner-platform-device.adb:1408
commands 3
silent
set language ada
printf "PHYSICAL_SUBGROUP_PROPERTIES\n"
print wide.width
print sizing.least
print sizing.most
continue
end
set language c
break *model_runner__platform__device__products__open
commands 4
silent
set language ada
printf "SIMULATED_NO_FULL_64\n"
print on.full_subgroup_most
set on.full_subgroup_most := 32
print on.full_subgroup_most
continue
end
run test --only "native Inkling : optional native Vulkan Q4T relative attention and metadata bounds" --timed
