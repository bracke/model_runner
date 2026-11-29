set pagination off
set confirm off
set language c
break model_runner-platform-device-products-open.adb:3628
run test --only "native Inkling : native Vulkan GSQ products match independent reference" --timed
set language ada
printf "GENERIC_PIPELINE_BUILT\n"
print shader.size
print pipeline
set $generic_line := pipeline
disable 1
set language c
break model_runner-platform-device-products-open.adb:3627
set language ada
condition 2 shader.size = 33060
continue
printf "FIXED_PIPELINE_READY_TO_CREATE\n"
print shader.size
set $target := make_line
set $failed_module := module
disable 2
set language c
tbreak *$target
continue
printf "INJECTED_FIXED_PIPELINE_ALLOCATION_FAILURE\n"
return (int)-1
break model_runner-platform-device-products-open.adb:3636
continue
set language ada
printf "FAILED_FIXED_MODULE_RELEASE\n"
print module
print $failed_module
set $release := destroy
disable 4
set language c
tbreak *$release
continue
printf "DESTROY_SHADER_MODULE_CALLED\n"
print/x $rsi
if (unsigned long)$rsi != (unsigned long)$failed_module
quit 1
end
break *((char *)model_runner__platform__device__products__run + 0x27ea1)
commands 6
silent
set language c
if (unsigned long)$rdx == (unsigned long)$generic_line
printf "GENERIC_FALLBACK_DISPATCH %lu\n", (unsigned long)$rdx
end
continue
end
break model_runner-platform-device-products.adb:3684
commands 7
silent
set language ada
printf "GENERIC_PIPELINE_RECOVERY\n"
print item.reference_iq3_s_line
print item.reference_iq3_s_shader
print $generic_line
continue
end
continue
