set pagination off
set confirm off
set language c
break *model_runner__backend__device__dispatch_batch
commands 1
silent
set language ada
printf "REFERENCE_QUERY_TILE_CALL\n"
print count
print weight.format
print weight.rows
print model_runner.backend.device.engine.reference_batch_shader
print model_runner.backend.device.engine.reference_batch_line
print model_runner.backend.device.engine.reference_line
continue
end
run test --only "native Inkling : optional native Vulkan reference integer products" --timed
