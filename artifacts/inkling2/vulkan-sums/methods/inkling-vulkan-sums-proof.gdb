set pagination off
set confirm off
set language c
break *model_runner__backend__device__dispatch_batch
commands 1
silent
set language ada
if count = 128 and weight.rows = 10
printf "REFERENCE_SUMS_CALL\n"
print count
print weight.format
print weight.rows
print model_runner.backend.device.engine.reference_sums_round_line
print model_runner.backend.device.engine.reference_sums_line
print model_runner.backend.device.engine.reference_sums_batch_line
print model_runner.backend.device.engine.reference_line
end
continue
end
run test --only "native Inkling : optional native Vulkan reference integer products" --timed
