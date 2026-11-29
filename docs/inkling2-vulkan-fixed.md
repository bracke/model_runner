# Native fixed-format IQ3_S pipeline

Status: selected after the observed rate gain.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.45 | 17.50 |
| Decode, tok/s | 3.74 | 3.75 |
| Prefill plus decode, s | 134.489 | 134.099 |
| Reported loading, s | 9.176 | 9.941 |

Observed changes: +0.3% prefill and
+0.3% decode. Both output digests are `9977ef59adbab3e1`.
One measured candidate pass follows the internal warmup, against the saved
metadata-reuse result. The control was not rerun. Both use eight threads,
batch 128, integer activations, context 2304, a 12 GiB device budget and a
20 GiB process scope with swap disabled. Repacking, drafting and timeline
capture are off. Observed gains have no minimum percentage cutoff; both rates
and tradeoffs are reported. One run does not establish repeatability.
Feed-forward phase accounting is 38.684 versus
38.449 s, including host and GPU work.

`FIXED_GSQ_FORMAT=16` specializes the compressed GSQ shader for IQ3_S.
The compiler can eliminate other-format branches and use constant loop bounds.
Only IQ3_S dispatches can select it. The original generic GSQ pipeline remains
for all four formats and as fallback; existing integer-dot and Float64 gates
remain. Products, factors, scales, FP32 FMA streams and final folds retain
their order. All 168 prior SPIR-V variants remain byte-identical.

One additional shader module and pipeline are owned by the existing engine.
Failure releases the module and preserves the generic pipeline; close releases
and clears both new handles. No persistent tensor buffer, layout, dispatch
geometry, weight expansion or second runtime was added. All earlier GSQ and
attention optimizations remain.

All 81 focused checks passed. GDB confirms 36 actual Vulkan binds use the
fixed pipeline. All 3,240 fixture values match the saved retained build exactly.
Injecting an allocation failure into creation of only the optional pipeline
confirms the shader-destruction callback, 144 generic fallback binds and another
3,240 exact matches. Both checks cover independent goldens, counts 1..9,
all four formats, shifted host buffers and output guards. Cleanup clears both
new handles. The bind probe is an instruction offset in the recorded release
test binary, and is tied to its binary manifest. Host slice offsets check
cache/slice handling; their device bases are normalized.

All 254 original fixtures and the protected CPU integer kernel remain unchanged.
No tolerance changed. Matching generation is not a new independent full-model
conformance suite. No fresh CPU, 16K/32K, full-release or autonomous coding
benchmark is claimed. Process RSS excludes some driver allocations.
See [the evidence](inkling2-vulkan-fixed-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-fixed/).
