set pagination off
set confirm off
set language c
break model_runner-platform-device-products-open.adb:3629
commands 1
silent
set language ada
if shader.size = 32936
printf "UNROLLED_IQ3_S_PIPELINE_BUILT\n"
print shader.size
print module
print pipeline
end
continue
end
run test --only "native Inkling : native Vulkan GSQ products match independent reference" --timed
