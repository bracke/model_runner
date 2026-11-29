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
break model_runner-platform-device-products-open.adb:3626
commands 2
silent
set language ada
printf "GSQ_SCALAR_SELECTION_CONTROL\n"
print on.integer_dot
set on.integer_dot := false
print on.integer_dot
continue
end
run test --only "native Inkling : native Vulkan GSQ products match independent reference" --timed
