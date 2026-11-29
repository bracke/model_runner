# Native explicit IQ3_S group products

Status: neither experiment selected; qualified baseline retained.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

The qualified v29 baseline remains the active default. The first trial has
a small decode gain but slower prefill and substantially higher loading;
the optimized trial improves neither token rate. Both experiments are saved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Expanded groups | Expanded groups, -Os |
| --- | ---: | ---: | ---: |
| Prefill, tok/s | 17.50 | 17.47 | 17.46 |
| Decode, tok/s | 3.75 | 3.76 | 3.75 |
| Prefill plus decode, s | 134.099 | 134.255 | 134.399 |
| Reported loading, s | 9.941 | 14.494 | 10.048 |

Observed changes: -0.2% prefill and
+0.0% decode. Both output digests are `9977ef59adbab3e1`.
Each candidate has one measured pass after its own internal warmup, against
the same saved fixed-format control. The control was not rerun. Both use eight threads,
batch 128, integer activations, context 2304, a 12 GiB device budget and a
20 GiB process scope with swap disabled. Repacking, drafting and timeline
capture are off. Observed gains have no minimum percentage cutoff; both rates
and tradeoffs are reported. One run does not establish repeatability.
Feed-forward phase accounting is 38.449 versus
38.534 s, including host and GPU work.

`UNROLL_IQ3_S` explicitly evaluates the fixed-format shader's eight integer
groups instead of its inner loop, exposing constant group indices to the
compiler. Each group retains its packed signed-byte dot and odd scale factor.
The expansion visits the original 256 coordinates exactly once. The maximum
absolute integer block product is 1,904,640, below int32 overflow, so integer
sums stay exact. Float scaling, FP32 FMA streams and the final binary64 fold
remain in their original order. Compile-time guards require fixed IQ3_S and
the packed-dot/factor variant. Other formats keep the original loop.

All 168 other SPIR-V variants remain byte-identical. The size-optimized candidate applies `-Os` only to this fixed shader, reducing
its SPIR-V from 32,936 to 26,440 bytes. Both variants passed all 81 focused
checks and all 3,240 exact fixture comparisons independently. The initial
variant remains under `unoptimized/` with its patch, source/binary manifests,
checks and timing logs. No new pipeline, buffer,
layout, dispatch geometry, weight expansion or runtime was added. Initialization,
routing and cleanup source hashes match the previous qualified build; its
[failure and cleanup evidence](inkling2-vulkan-fixed-evidence.json) is retained
without rerunning those unchanged probes. All prior optimizations remain.

All 81 focused checks passed. The live pipeline probe confirms the new shader
loaded. All 3,240 fixture values match the retained build exactly, including
independent goldens, counts 1..9, all four formats, shifted host buffers and
output guards. Host offsets test cache/slice handling; their device bases
are normalized. All 254 original fixtures and the protected CPU integer
kernel remain unchanged. No numerical tolerance changed.

Matching generation is not a new independent full-model conformance suite.
No fresh CPU, 16K/32K, full-release or autonomous coding benchmark is claimed.
Process RSS excludes some driver allocations.
See [the evidence](inkling2-vulkan-unroll-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-unroll/).
