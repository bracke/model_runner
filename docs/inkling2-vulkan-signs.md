# Native GSQ packed sign masks

Status: selected after the observed rate gain.
IQ3_S weights, Q4T and three-loop execution are preserved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.42 | 17.44 |
| Decode, tok/s | 3.54 | 3.57 |
| Prefill plus decode, s | 135.625 | 135.340 |
| Reported loading, s | 9.184 | 9.449 |

Observed changes are +0.1% prefill and
+0.8% decode. Both outputs have digest `9977ef59adbab3e1`.
One measured candidate pass follows the existing internal warmup and is
compared with the saved retained packed-dot result. The control was not rerun.
Both use eight threads, batch 128, integer activations, context 2304, a 12 GiB
device budget and a 20 GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. There is no minimum percentage cutoff
for a correctness-qualified observed gain. Both rates and any tradeoff are
reported; one run does not establish repeatability or a confidence interval.
Existing feed-forward phase accounting reports 39.513 s
in the control and 39.426 s in the candidate, including host
and GPU execution.

The optional packed-dot GSQ variant expands its four-bit sign nibble with:

```glsl
uint sign_bits = (selected * 0x00204081u) & 0x01010101u;
uint mask = sign_bits * 255u;
return (grid ^ mask) + sign_bits;
```

The first multiply copies the nibble at offsets 0/7/14/21. Its four source
bits land at byte starts 0/8/16/24 without overlapping. Multiplying the
spaced bits by 255 produces each byte's zero-or-255 mask. Those same spaced
bits supply the existing signed-byte correction. This replaces four
separate byte-mask constructions. Every decoded byte, integer factor,
activation word, scale, FP32 FMA stream and final binary64 fold is unchanged.

Only the existing packed-dot variant enables `PACKED_SIGNS`. The original
scalar variant and host capability/failure fallback remain. All 166 other
SPIR-V variants are byte-identical. No API, tensor buffer, persistent memory,
weight expansion, dispatch geometry or second runtime is added.

All 81 focused registered checks passed. An exhaustive independent per-byte
comparison covers 393,216 quad cases and 1,572,864 decoded weights across both
complete IQ3 grid tables, all 256 sign bytes and both four-byte halves. All 16
nibble patterns are included. The native test's 810 fixture output values
match the saved retained packed-dot build bit for bit, across four formats
and counts 1..9. Independent golden checks and output guards also pass. The
control fixture run was not repeated. All 254 original fixture files and the
protected CPU integer kernel are unchanged; no acceptance tolerance changed.

The first generation-helper attempt compiled the shader but missed the old
constant due to Ada identifier capitalization. The helper was corrected to
match names without case before generating and qualifying the native build.
It records the task-start shader hash for the modified variant.

The matching generation digest supplements focused checks; it is not a new
independent full-checkpoint conformance suite. Optional checkpoint tests
retain their existing environment requirements. No fresh CPU comparison,
16K/32K, full-release or autonomous coding benchmark is claimed. CPU remains
the prior recommendation. Process RSS excludes some driver allocations on
the shared-memory GPU. Driver occupancy was not measured.

See [the evidence](inkling2-vulkan-signs-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-signs/).
