# Native GSQ small-block packed dots

Status: selected after the observed rate gain.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.44 | 17.43 |
| Decode, tok/s | 3.59 | 3.73 |
| Prefill plus decode, s | 135.251 | 134.617 |
| Reported loading, s | 9.167 | 9.750 |

Observed changes are -0.1% prefill and
+3.9% decode. Both outputs have digest `9977ef59adbab3e1`.
One measured candidate pass follows the existing internal warmup, compared
with the saved containing-word-read result. The control was not rerun.
Both use eight threads, batch 128, integer activations, context 2304, a 12 GiB
device budget and a 20 GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. Correct observed gains have no minimum
percentage cutoff. Both rates and any tradeoff are reported; one run does
not establish repeatability. Existing feed-forward phase accounting is
39.267 s versus 38.644 s, including
host and GPU execution.

`PACKED_SMALL` extends the existing optional integer-dot GSQ shader to
IQ4_NL and Q2_0 tensors within this checkpoint. Each quartet retains exactly
the same signed weights and integer product sum. The IQ4_NL path selects
the original nibble plane and nonlinear lookup values. The Q2_0 path spreads
the four two-bit codes into byte positions, adds 127 without byte carries,
and XORs each sign bit to encode -1, 0, 1 and 2.

Physical block selection, scale conversion, even/odd ordered FP32 FMAs and
final floating-point folds are unchanged. All 166 other SPIR-V variants
remain byte-identical. No tensor buffer, dispatch geometry, memory allocation,
weight expansion or second runtime was added. The original scalar variant
and host capability/failure fallback remain.

All 81 focused registered checks passed. Packing checks exhaust all 256 Q2_0
bytes and all 65,536 IQ4_NL nibble quartets in each plane (131,072 cases),
with nonzero unused nibbles guarding masking. All 3,240 native fixture values
match the saved retained build exactly: 810 baseline values and 2,430 values
for shifted host buffers. Independent golden comparisons, counts 1..9,
four formats and output guards also pass. Host slice offsets test cache and
slice handling; native placement normalizes device bases. All 254 original
fixtures and the protected CPU integer kernel are unchanged. No numerical
acceptance bound changed.

Matching generation supplements focused checks; it is not a new independent
full-checkpoint conformance run. Optional checkpoint tests retain their existing
environment requirements. No fresh CPU, 16K/32K, full-release or autonomous
coding benchmark is claimed. Process RSS excludes some driver allocations.
See [the evidence](inkling2-vulkan-small-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-small/).
