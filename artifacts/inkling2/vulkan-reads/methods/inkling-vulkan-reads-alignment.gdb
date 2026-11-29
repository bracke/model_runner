set pagination off
set confirm off
set language c
break model_runner-platform-device-products-open.adb:3614
commands 1
silent
set language ada
printf "GSQ_PIPELINE_BUILT\n"
print shader.size
print module
print pipeline
continue
end
set language c
break model_runner-platform-device-products-run.adb:5323
commands 2
silent
set language ada
printf "NATIVE_GSQ_BYTE_BASE\n"
print shape.base
print shape.packing
print shape.rows
continue
end
run test --only "native Inkling : native Vulkan GSQ products match independent reference" --timed
