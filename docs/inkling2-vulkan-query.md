# Native Vulkan projection batching

The IQ3_S/Q4T decoder can reuse native quantized weight decoding across four
prompt tokens. The new fixed shader keeps the existing engine, rounded-input
buffers, model/session ownership and physical weight cache. All 163 previous
SPIR-V variants are byte-identical; single-token and GSQ expert kernels remain.

## Measured comparison

| Same 2048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 12.57 | 16.10 |
| Decode, tok/s | 3.47 | 3.54 |
| Measured prefill plus decode, s | 181.387 | 145.267 |
| Reported model loading, s | 10.197 | 9.895 |

The single-sample changes are +28.1% prefill and
+2.0% decode. Both produced digest `9977ef59adbab3e1`.
The control is the saved previous one-row-attention measurement; it was not
run again. The candidate uses one internal warmup and one measured pass.
Both use eight threads, batch 128, integer activations, context 2304, no
repacking or drafting, a 12 GiB device budget and the existing 20 GiB process
scope with swap disabled. Timeline capture is off. This is one observed
comparison without confidence intervals. Decode uses its original kernel;
its rate difference is not evidence of a separate decode optimization.

## Implementation

The previous reference-integer shader gives one query its own workgroup.
The added `QUERY_TILE=4` variant decodes each weight word once and applies it
to up to four queries. Every query retains the original eight FP32 FMA
streams, block order and final fold. Q4_K's four minimum streams, Q5_K's
ordered integer bias fold and Q6_K's integer offset correction preserve their
reference arithmetic. No floating weight expansion is used.

The native sequence dispatcher selects it only for Q4_K, Q5_K, Q6_K, Q5_0 and
Q8_0 reference products with at least four queries and an available pipeline.
The Y dispatch dimension rounds up by four; guards protect both activation
reads and outputs in the last partial tile. The original matrix-row bounds
remain. Optional allocation failures retain the original native pipeline.
Module and pipeline ownership/cleanup stay in the existing device engine.
The model's IQ3_S experts, Q4T cache and three loop visits are unchanged.

Shader generation uses the existing installed glslang 16.6.0 and repository
shader writer, with the recipe recorded in `tests/bin/compile_shaders`. The added
workgroup uses bounded local query accumulators and shared reduction arrays;
no persistent tensor workspace, new device feature or runtime is introduced.

## Verification and limits

All 80 focused registered AUnit checks passed. The native integer test compares
exact bits against the protected independent scalar lane implementation using
unchanged independently generated quantization fixtures. It covers five
formats, counts 1..17, additional 4/5/7/8/9/16/17/31/32/33/63/64/65/127/128
query boundaries, matrix row groups of 2 and 10, mixed/grouped products, zero
and signed-zero inputs, ties and extreme scales. Unrequested output tails
remain untouched. The original CPU integer-kernel source and 254 original
fixture files are unchanged; production binaries have no profile runtime.

A debugger-only native test records a non-null distinct four-query pipeline
for 128-token, 10-row calls in every supported format. The regular device API
has no CPU-computation fallback. Full-model comparison retains all 64 output
tokens and their digest. Optional external-checkpoint suites require their
existing environment; no new independent full-checkpoint conformance,
coding-quality benchmark or full release verification is claimed.

CPU remains the recommended backend based on prior evidence; it was not timed
again here. Reported process RSS does not include all driver allocations on
this shared-memory GPU. See [the evidence](inkling2-vulkan-query-evidence.json)
and [patch, logs and methods](../artifacts/inkling2/vulkan-query/).
