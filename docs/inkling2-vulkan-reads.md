# Native GSQ containing-word reads

Status: selected after the observed rate gain.
IQ3_S weights, Q4T and three-loop execution are preserved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.44 | 17.44 |
| Decode, tok/s | 3.57 | 3.59 |
| Prefill plus decode, s | 135.340 | 135.251 |
| Reported loading, s | 9.449 | 9.167 |

Observed changes are +0.0% prefill and
+0.6% decode. Both outputs have digest `9977ef59adbab3e1`.
One measured candidate pass follows the existing internal warmup and is
compared with the saved packed-sign result. The control was not rerun.
Both use eight threads, batch 128, integer activations, context 2304, a 12 GiB
device budget and a 20 GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. Correct observed gains have no minimum
percentage cutoff. Both rates and any tradeoff are reported; one run does not
establish repeatability or a confidence interval. Existing feed-forward phase
accounting is 39.426 s versus 39.267 s,
including host and GPU execution.

The existing packed-dot/sign GSQ variant adds `PACKED_READS`: half scales and
32-bit fields are read from their containing uint words, with a second load
only when the requested field crosses the word boundary. Aligned 32-bit reads
return before the shift/merge, avoiding a shift by 32. Half conversion uses
the same lower 16 bits and the same unpack operation as before. Every field
value and the set of containing-word addresses are preserved. No additional
padding or alignment requirement is introduced.

Integer products, factors, activation layout, scales, FP32 FMA streams and
the final binary64 fold are unchanged. All 166 other SPIR-V variants remain
byte-identical. No API, tensor buffer, dispatch geometry, persistent memory,
weight expansion or second runtime is added. The original scalar variant and
existing host fallback remain.

All 81 focused registered checks passed. Independent byte-array encoding tests
cover 262,144 half cases and 786,688 word cases at alignments 0/1/2/3, including
nonzero neighboring bytes, decomposed high/low halves and single-bit bases.
Read-word sets match the old helpers for each field width and alignment.
All 3,240 native fixture results match exactly: 810 against the saved retained
build and 2,430 for host weight offsets 1/2/3 against offset 0. Golden fixture
checks, counts 1..9 across four formats, and output guards pass. Distinct
immutable weight buffers prevent stale cache entries from masking offsets.

GDB shows that native placement normalizes these host slices to matrix base 0.
The native offset test therefore checks slice/cache handling; it does not
claim device bases 1/2/3. All four helper alignments are separately covered by
the bit/footprint tests. All 254 original fixtures and the protected CPU integer
kernel are unchanged, and no numerical acceptance bound changed.

A matching generation digest supplements focused checks; it is not a new
independent full-checkpoint conformance suite. Optional checkpoint tests keep
their existing environment requirements. No fresh CPU comparison, 16K/32K,
full-release or autonomous coding benchmark is claimed. CPU remains the prior
recommendation. Process RSS excludes some driver allocations; driver occupancy
was not measured. See [the evidence](inkling2-vulkan-reads-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-reads/).
