# Could Inkling 2 Mini run faster on the GPU? An experiment design

Status: designed and run 2026-12-01; results at the end.

## Why the question

Every other model this program runs is much faster on the 780M than on the
CPU. Inkling 2 Mini (GSQ-RCO IQ3_S) is the exception: the last measured native
Vulkan path read prompts at about 17.5 tok/s and generated at about 3.7 tok/s
(see `inkling2-vulkan-*.md`), against 35 and 10.6 tok/s on the CPU at the
time of writing. The likely reasons:

1. A token is many small steps. Layers 6..17 run three times, 48 layer
   passes a token, each with Inkling's own operations: the loop controller,
   depth mixing over earlier blocks, convolutions, relative-position
   attention and the q4t cache. The device path was ported operation by
   operation, so a token is over a thousand small GPU jobs with the host
   waiting on several of them. One profile measured 0.36 s of GPU work in a
   56 s pass (`inkling2-gpu-profile.md`).
2. The experts are tiny: 128 a layer, 8 used, 1,152 wide; 384 small expert
   products a token. A GPU needs large matrices to fill its cores.
3. The arithmetic is pinned to a reference order. Changing it costs task
   success (the IQ4_XS gate experiment fell from 9/9 to 7/9 graded `/work`
   cases), so the device keeps binary32 activations and cannot use its usual
   fast reductions.
4. The GPU shares the CPU's memory (about 47 GB/s peak on this machine), so
   generation, which is bound by reading weights, gains nothing from it.
5. The tuning went into the CPU path.

Prompts need compute rather than bandwidth, and the 780M has several times
the CPU's (about 5.9 TFLOPS measured). The experiment asks whether a
whole-token device path -- all 48 passes, routing and controller on the
device, no host round trips -- could beat the CPU, before building one.

## Part A: the GPU's compute for Inkling, without overhead (upper bound)

1. Run the existing device path on the 1,082-token prompt and on 64 generated
   tokens with its GPU timeline on; it records each job's GPU time.
2. Sum the GPU time per token by operation: expert products, attention,
   projections, output head.
3. Operations still on the host in that path (controller, depth mixing,
   routing): count their measured CPU time as a stand-in; on the device they
   should cost less.
4. Pass for prompts: ideal time per prompt token at most 60% of the CPU's
   current 28 ms (1/35 s). Otherwise even a perfect device path cannot win by
   enough to repay the work.

## Part B: fixed overhead of one whole token on the device

1. A small Vulkan test: one command buffer of N tiny compute jobs separated by
   barriers, N = 500, 1,000 and 2,000 (Part A's timeline gives the real
   count, about 25 jobs a layer pass times 48 passes).
2. Time it on the 780M at its working clock (clock keeper on).
3. Pass for generation: that overhead plus Part A's ideal generation time
   under the CPU's 94 ms a token. Overhead alone above about 40 ms means the
   device cannot win generation, and only prompts are worth porting.

## Part C: can the device reproduce the exact arithmetic?

1. Give the three heaviest kernels (IQ1_S gate/up, Q2_0 down, attention
   scores) identical inputs on CPU and device and compare the outputs bit for
   bit.
2. The CPU order is fixed: binary32 FMA chains with per-block scales. The
   device needs the same order inside each lane, which may mean fixed-order
   sums instead of tree reductions.
3. Pass: bit-identical, or identical at a known cost. Fail: the plan would
   need a graded `/work` panel on a relaxed device path, with the risk the
   IQ4_XS experiment showed.

## Decision

1. Device prompts are worth building if A and C pass. Prompts are about half
   of `/work` time.
2. Device generation is worth building only if B passes too; with shared
   memory bandwidth, expect at most a small gain.
3. If A and C pass but B fails: a hybrid with prompts on the device and
   generation on the CPU. The engine already splits work between the two for
   other models.

## Conditions

1. About half a day: Part A uses the existing device timeline; Part B is a
   new test of about 100 lines; Part C reuses the kernel-bench inputs
   (`tests/obj/kernel-bench*`).
2. All three use the GPU and the model's 12 GiB device budget: no `/work`
   panel or other model job at the same time; device memory is outside the
   process's memory limit.
3. Check first that no other session is using the GPU.

## Results (2026-12-01, build 75ac1a7e)

Settings as the earlier device measurements: `--arith int8 --kv-cache q4t
--repack none --no-paged --expert-cache 0 --context-size 2304`, 1,082-token
prompt, 65 generated tokens, `--device-memory 12G` for the device.

### Part A: the existing device path

1. Prompt 4.48 tok/s, generation 4.05 tok/s (CPU, same settings: 33.81 and
   9.00). The device path reads a prompt one position at a time.
2. GPU busy 329.0 s in 575,794 jobs over 1,147 positions: about 500 jobs and
   287 ms of GPU work a position. The CPU spends 28 ms a prompt token.
3. The exact-arithmetic single-position products are slow: a 3072x2304
   Q4_K/Q5_K product takes 230 to 960 us of GPU time (about 5 to 17 GB/s),
   the 200,058x2304 Q5_K output head 21.4 ms. GPU clock mean 1,753 MHz.
4. Verdict: the existing path fails by an order of magnitude. It does not
   say what batched prompt kernels would do: about 8 GFLOP a token (experts
   about 3.1 G multiply-adds over 48 passes, projections about 0.85 G) is
   1.4 ms at the 780M's measured 5.9 TFLOPS and about 7 ms at 20% of it,
   against the CPU's 28 ms. The potential exists only for batched kernels.

### Part B: fixed cost of chained jobs

TinyLlama Q4_K_M on the device, `--device-timeline`: 81.4 tok/s, 12.3 ms a
token wall against 10.7 ms of GPU work, about 290 chained jobs a token. At
most about 6 us a job; for Inkling's 1,200 to 2,000 jobs a token, 7 to 12 ms.
Passes the 40 ms threshold. Generation still reads the same weights over the
same 47 GB/s memory the CPU already uses at 41 to 43 GB/s, so a device
generation path can at best reach the CPU's speed.

### Part C: exact arithmetic

Same settings, same prompt: the device path's output digest is
`a88adf8a9dd820ee`, the CPU's `ff3f9f49a0716632`. The existing device path does
not reproduce the CPU's arithmetic and generates different tokens. Whether
batched device kernels can follow the CPU's order (int8 block dots, binary32
FMA chains a lane, the fixed fold) at useful speed is not answered by
anything that exists.

### Decision

1. Generation on the device: no. Bandwidth-bound like the CPU, plus job
   overhead; at best parity.
2. Prompts on the device: undecided, and only worth building if exact
   batched kernels exist. The deciding experiment is one prototype: a
   batched device kernel for one heavy product (an IQ1_S expert gate/up, or
   a Q4_K projection, 64 positions) that matches the CPU bit for bit, and its
   throughput. At 5x the CPU's per-token rate or better, a device prompt
   path (the hybrid: prompts on the device, generation on the CPU) is worth
   building; below 2x it is not.

## Prototype: exact batched Q4_K on the device (2026-12-01)

The device already has exact integer products (`row_product_reference.comp`,
opt-in through `MODEL_RUNNER_INKLING_REFERENCE_GPU`): every lane's integer
dot, binary32 FMA stream and fold as the CPU's, held bit for bit by the test
`optional native Vulkan reference integer products`. The benchmark
(`KERNEL_BENCH_DIR=... KERNEL_BENCH_VECTORS=64 KERNEL_BENCH_DEVICE=1`, the
model's own 3072x2304 Q4_K matrices, 64 queries) now times the device beside
the CPU and counts differing outputs.

| Q4_K 3072x2304, 64 queries | time | GFLOPS | differing outputs |
| --- | ---: | ---: | ---: |
| CPU, 9 threads | 1,780 us | 509 | -- |
| device, existing 4-query batch kernel (with upload, packing, read-back) | 5,578 us | 162 | 0 |
| device, 16 queries a decode, word decode, staged activations and sums (kernel alone) | 1,751 us | 518 | 0 |
| plus header words decoded once a block, staged scales (kernel alone) | 1,361 us | 666 | 0 |
| four rows an invocation, 8 queries (register spill) | 2,603 us | 348 | 0 |

Exactness is not the obstacle: every version matched the CPU bit for bit.
Speed is. The CPU's lane structure fixes about 250 instructions per row,
query and 256-weight block (eight lanes, one integer dot and scale a group,
an FMA a block), which bounds a tuned exact kernel at an estimated 2 to 2.5x
the CPU for this product, short of the 5x the decision asked for. The expert
products (IQ1_S grid, Q2_0), half of a prompt's time, have no exact batched
device kernel and decode more per weight.

Verdict: a device prompt path for Inkling is not worth building on this
machine. The prototype's shader changes were not kept; the benchmark's
device leg was.

## Qwen4 (2026-12-05)

Measured separately in `qwen4-gpu.md`: llama.cpp's best 780M split reads Qwen4 prompts
1.9-2.25x faster than our CPU path, generation 1.1x; a per-product device hybrid measured
slower than the CPU. The whole-layer port was then built (`qwen4-gpu.md` sections 5-6):
prompts now read 2.2-3.5x the CPU and past llama.cpp's split once warm, generation stays on
the CPU, and the device reads Qwen4's prompts unasked where it and the host have the room
(section 7). It holds none of the weights since section 8, which keeps the host's cache
holding the experts for the tokens after a device prompt.
