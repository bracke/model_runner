# Inkling's product kernels against llama.cpp

Measured 2026-11-30 on the 7840U. The optional test "native Inkling :
optional kernel throughput on the model's own tensors" (`KERNEL_BENCH_DIR`,
`KERNEL_BENCH_TEAM`) times `Mat_Mul_Range_Packed` as the runtime calls it
for Inkling: reference activations, one vector, on the model's own tensors
cut out of `Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf`. llama.cpp: `test-backend-ops
perf -b CPU -o MUL_MAT` at 5047748f1, eight threads. llama.cpp is the floor
here, not the goal.

## Inkling's own shapes, more matrices than the caches hold

| Format (use) | Shape | 1 thread | 9 threads |
|---|---|---:|---:|
| IQ1_S (expert gate/up) | 2304×2304 | 3.2 GB/s | 13.8 GB/s |
| Q2_0 (expert down) | 2304×1152 | 8.1 GB/s | 28.1 GB/s |
| Q4_K (attention) | 3072×2304 | 8.6 GB/s | 40.0 GB/s |
| Q5_K (attention) | 1024×2304 | 8.6 GB/s | 29.4 GB/s |
| Q6_K (attention) | 2304×3072 | 9.7 GB/s | 34.4 GB/s |

IQ4_XS has no integer row kernel (floating-point path; see
[the IQ4_XS trial](inkling2-iq4xs-rows-null.md)).

## llama.cpp's shape, 4096×14336, one matrix reused, eight threads

Built from Inkling's own blocks (a K-quant or IQ1_S block is independent of
its neighbours).

| Format | model_runner | llama.cpp | llama.cpp faster by |
|---|---:|---:|---:|
| IQ1_S (11.5 MB, in L3) | 598 µs | 525 µs | 1.14× |
| Q4_K (33 MB) | 823 µs | 373 µs | 2.2× |
| Q6_K (48 MB) | 1,367 µs | 779 µs | 1.75× |

Inkling's attention projections (Q4_K-Q6_K, about 50 ms of a ~120 ms token)
run below the floor by about twice. They take the reference path
(`Reference_Products`, which keeps the pinned llama.cpp reference's byte
arithmetic and FP32 chain order; see [verification](inkling2-verification.md)),
so a faster kernel with the same order need not change any result. The expert gate/up (IQ1_S) is 14 % below it.

## Step 1: no per-block scale copying (2026-11-30)

A streamed row's Q4_K/Q5_K scales are unpacked a row at a time in one loop
(they were unpacked a block at a time, behind a call and a range check), and
a single vector reads Q6_K's coefficients where they lie in the block. Same
bytes to the same kernels; 200-token output identical.

| Format | before | after | llama.cpp |
|---|---:|---:|---:|
| Q4_K | 823 µs | 570 µs | 373 µs |
| Q6_K | 1,367 µs | 934 µs | 779 µs |

Generation, three alternated pairs each order, 1,145-token prompt: 7.57 to
7.71 tok/s; prompt reading level (28.88 against 28.80).

## Step 2: one-vector Q4_K and Q6_K loops (2026-11-30)

Masks made once before the loop; each 32 bytes of both rows loaded once
(Q4_K for both nibbles; Q6_K's low and high bits each once). Same integer
sums, identical output. Best of five, alternated twice, eight threads:

| Format | before | after | llama.cpp |
|---|---:|---:|---:|
| Q4_K | 513 µs | 455 µs | 373 µs |
| Q6_K | 782 µs | 754 µs | 779 µs |

End to end, generation is level (7.66 against 7.71, three pairs both
orders): Q4_K-Q6_K products are about 15 ms of a 120 ms token
(per-job timings), not the whole projection stage, which also holds the
IQ4_XS gate's floating-point path and BF16 products. About 40 ms a token is
spent outside every pool job, which is the larger unexplained part.
