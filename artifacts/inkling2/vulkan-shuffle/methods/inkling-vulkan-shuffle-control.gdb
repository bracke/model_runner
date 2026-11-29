set pagination off
set confirm off
set language c
break model_runner-platform-device-products-open.adb:1182
commands 1
silent
set language ada
printf "SHUFFLE_CAPABILITY\n"
print on.shuffle_subgroups
set on.shuffle_subgroups := false
printf "SIMULATED_NO_SHUFFLE\n"
print on.shuffle_subgroups
print on.full_subgroup_least
print on.full_subgroup_most
continue
end
set language c
break model_runner-platform-device-products-open.adb:1188
commands 2
silent
set language ada
printf "SHUFFLE_MODULE_CREATED\n"
print request.size
print made
continue
end
set language c
break model_runner-platform-device-products-open.adb:1197
commands 3
silent
set language ada
printf "RETAINED_WAVE_MODULE_CREATED\n"
print request.size
print made
continue
end
set language c
break model_runner-platform-device-products-open.adb:2629
commands 4
silent
set language ada
printf "FULL_SUBGROUP_PIPELINE_REQUEST\n"
print pin.required
print request.stage.flags
print request.stage.module
continue
end
run test --only "native Inkling : optional native Vulkan Q4T relative attention and metadata bounds" --timed
