set pagination off
set confirm off
set language c
break model_runner-platform-device-products-open.adb:3613
run test --only "native Inkling : native Vulkan GSQ products match independent reference" --timed
set language ada
printf "PACKED_DOT_PIPELINE_READY_TO_CREATE\n"
print shader.size
set $target := make_line
set $failed_module := module
disable 1
set language c
tbreak *$target
continue
printf "INJECTED_OPTIONAL_PIPELINE_ALLOCATION_FAILURE\n"
return (int)-1
break model_runner-platform-device-products-open.adb:3617
continue
set language ada
printf "FAILED_MODULE_RELEASE\n"
print module
print $failed_module
disable 3
set language c
break model_runner-platform-device-products-open.adb:3614
continue
set language ada
printf "SCALAR_PIPELINE_RECOVERY\n"
print shader.size
print module
print pipeline
disable 4
continue
