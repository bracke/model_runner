# Could Inkling 2 Mini run faster on the GPU? An experiment design

Status: designed 2026-12-01, not yet run.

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
