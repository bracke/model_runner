set pagination off
set confirm off
starti test --only "native Inkling : native Vulkan GSQ products match independent reference" --timed
set language c
break model_runner-platform-device-products-open.adb:3629
commands 1
silent
set language ada
if shader.size = 33060
printf "FIXED_FORMAT_PIPELINE_BUILT\n"
print shader.size
print module
print pipeline
set $fixed_pipeline := pipeline
end
continue
end
set language c
break *((char *)model_runner__platform__device__products__run + 0x27ea1)
commands 2
silent
set language c
if (unsigned long)$rdx == (unsigned long)$fixed_pipeline
printf "IQ3_S_FIXED_FORMAT_DISPATCH %lu\n", (unsigned long)$rdx
end
continue
end
set language c
break model_runner-platform-device-products.adb:3684
commands 3
silent
set language ada
printf "FIXED_FORMAT_CLOSE_BEFORE\n"
print item.reference_iq3_s_line
print item.reference_iq3_s_shader
continue
end
set language c
break model_runner-platform-device-products.adb:3687
commands 4
silent
set language ada
printf "FIXED_FORMAT_CLOSE_AFTER\n"
print item.reference_iq3_s_line
print item.reference_iq3_s_shader
continue
end
continue
