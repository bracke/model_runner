# Native reference-packing synchronization

Status: selected. GSQ-RCO IQ3_S, Q4T and fixed three-loop execution remain.

| Same 2,048-token prompt and 64 output tokens | Saved shared-input control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.47 | 17.44 |
| Decode, tok/s | 3.77 | 3.79 |
| Prefill plus decode, s | 134.179 | 134.279 |
| Reported loading, s | 25.859 | 9.462 |

One measured candidate pass follows the existing internal warmup. The saved
control was not rerun. Both use eight threads, batch 128, integer activations,
context 2304, a 12 GiB device budget and a 20 GiB process scope with no swap.
No repacking, drafting or timeline capture. Both digests are `9977ef59adbab3e1`.
Observed changes are -0.17% prefill and
+0.53% decode. Loading varies between samples; its cause
has not been isolated. A single run does not establish repeatability.

The engine tracks the last reader of the shared packing descriptor.
A repack retains its existing barrier while any reader is outstanding, even
when it read the other half of the packing allocation. It omits the barrier
when no reader exists, or a preceding global compute dependency has already
completed every preceding reference reader. After a packing
visibility barrier, the engine records completion through the preceding
step, excluding the current product, which has not dispatched yet. Every
actual product dispatch records the descriptor's new last reader, including
products reusing a packed activation. State is local to one Run.
The pack-write to product-read visibility barrier always remains.
A preliminary per-region candidate was revised before timing after validation
reported shared-descriptor write-after-read hazards. Its log and source are
retained with the experiment; the final candidate keeps those dependencies.

This follows Vulkan's distinction between read-to-write execution ordering
and write-to-read visibility, described in the
[official synchronization examples](https://docs.vulkan.org/guide/latest/synchronization_examples.html).
The validated all-reference sequence permits no other packing-region writer.
Ordinary rounded products and normalization keep their existing logic.
No shader, quantization, route ordering or GPU allocation changes.
The engine adds one Natural diagnostic counter for skipped pre-pack barriers.

All 82 focused checks passed with the Khronos validation layer and synchronization
validation requested. All 59 native Inkling checks have no synchronization
hazards. The ordinary-attention regression test reports 18 write-after-read
and 36 read-after-write diagnostics, identical to an untimed run of that
test with the frozen pre-change binary. Its log and diagnostic counts are
retained separately; those existing issues are not fixed here. Logs also report an existing
`VUID-RuntimeSpirv-LocalSizeId-06434` initialization error: unchanged shaders
use LocalSizeId without the maintenance4 feature enabled. This is recorded
separately in the evidence; this experiment does not claim a clean core-validation
run or fix that feature-enablement issue. No unexpected validation error was allowed. The interleaved tests assert one skipped redundant barrier per chained-width
run, and no skipped barriers for independent inputs or the oversized fallback.
The A/B/B/A/B/A fixture exercises adjacent reuse, anchor reuse and a scratch
overwrite still requiring a reader barrier. Different offsets, Q8_0/Q4_K
layouts, an IQ3_S anchor and chained widths are tested at counts 1, 2, 4, 17,
and 128. There are 55,488 bitwise output comparisons over 61 successful
interleaved runs, 20 cancelled runs followed by fresh recovery, and five
invalid unchained-width refusals. Existing independent operator and weighted
mixture fixtures pass without tolerance changes. All 254 original fixtures,
169 embedded shader variants and the protected CPU kernel are unchanged.
Real generation retains 23,040 packing reuses per pass; the benchmark does
not expose the new barrier counter.

This is not a fresh full-model independent conformance suite or a full release
validation. No CPU, 16K/32K or autonomous coding benchmark was rerun.
See [evidence](inkling2-vulkan-fences-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-fences/).
