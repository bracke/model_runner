# Native IQ3_S index metadata reuse

Status: not selected; previous qualified source and binaries retained.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.50 | 17.48 |
| Decode, tok/s | 3.75 | 3.74 |
| Prefill plus decode, s | 134.099 | 134.300 |
| Reported loading, s | 9.941 | 32.693 |

Observed changes: -0.1% prefill and
-0.3% decode. Both output digests are `9977ef59adbab3e1`.
One measured candidate pass follows the internal warmup, against the saved
fixed-format result. The control was not rerun. Both use eight threads,
batch 128, integer activations, context 2304, a 12 GiB device budget and a
20 GiB process scope with swap disabled. Repacking, drafting and timeline
capture are off. Both rates and loading tradeoffs are reported without a
minimum percentage cutoff. One run does not establish repeatability.
Feed-forward phase accounting is 38.449 versus
38.491 s, including host and GPU work.

`PACKED_HIGH` reads the eight IQ3_S index-extension bytes as two words before
the block's eight groups. Each group selects its original byte from the held
words, then the unchanged decoder combines the same low index and high bit,
looks up the same grid and applies the same signs. Factors, scaling, FP32
FMA streams and the final binary64 fold keep their order. Compile-time guards
require fixed IQ3_S and packed block factors.

All 168 other SPIR-V variants remain byte-identical. No extra descriptor
padding, pipeline, tensor buffer, layout, dispatch geometry, weight expansion
or runtime was added. Initialization, routing and cleanup source hashes match
the qualified v29 build; its [failure and cleanup evidence](inkling2-vulkan-fixed-evidence.json)
is retained without rerunning unchanged probes. The earlier unrolling trials
remain saved separately and are not part of this candidate.

All 81 focused checks passed. Metadata checks cover 2,621,440 group-byte
comparisons across 327,680 patterns: every 16-bit pair in all four positions,
plus complementary mixed pairs across both words. Each group identity is
validated across all eight lanes. All four byte alignments touch exactly the
original containing words. The existing word-read helper is unchanged from
its prior bit/footprint qualification.

The live pipeline probe confirms the candidate shader loaded. All 3,240
fixture values match the retained build exactly, including independent goldens,
counts 1..9, all four formats, shifted host buffers and output guards. Host
offsets test cache/slice handling; their device bases are normalized. All 254
original fixtures and the protected CPU integer kernel remain unchanged.
No numerical tolerance changed.

Matching generation is not a new independent full-model conformance suite.
No fresh CPU, 16K/32K, full-release or autonomous coding benchmark is claimed.
Process RSS excludes some driver allocations. See
[the evidence](inkling2-vulkan-indices-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-indices/).
