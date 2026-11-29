# Native shared reference-input packing

Status: selected after the observed rate gain.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.50 | 17.47 |
| Decode, tok/s | 3.75 | 3.77 |
| Prefill plus decode, s | 134.099 | 134.179 |
| Reported loading, s | 9.941 | 25.859 |

Observed changes: -0.2% prefill and
+0.5% decode. Both output digests are `9977ef59adbab3e1`.
One measured candidate pass follows the internal warmup, against the saved
fixed-format result. The control was not rerun. Both use eight threads,
batch 128, integer activations, context 2304, a 12 GiB device budget and a
20 GiB process scope with swap disabled. Repacking, drafting and timeline
capture are off. Both rates and loading tradeoffs are reported without a
minimum percentage cutoff. One run does not establish repeatability.
Feed-forward phase accounting is 38.449 versus
38.178 s, including host and GPU work.

Each eight-expert mixture originally packed the shared caller input again
after the preceding expert's down projection reused the packing region.
The engine now retains that immutable input in the first half of the existing
4 MiB reference region, with changing inputs in the second half. Both halves
must fit all reference products. Otherwise the original single-region path
remains. Ordinary adjacent reuse remains, and sequences with no intervening
input change retain their prior behavior. The normalization region and full
8 MiB allocation are unchanged; no new allocation is added.

The key includes caller source identity, vector offset, width and rounding
layout (small half-scaled blocks versus super-blocks). Chained or named step
outputs cannot stand in for the immutable caller. The selection and ready
flag belong to one Run, so resets, failed sequences and cancellation cannot
make another run's packed data valid. Existing reference eligibility, shape,
finite-value validation and barriers remain. Quantization, expert arithmetic,
route order, weights and every one of the 169 shader variants are unchanged.
No public API or session ownership change is introduced.

The reported loading timer covers file/device/model preparation, before the
changed execution path. The preparation sources and all shaders are unchanged.
The higher loading sample is retained in the table; its cause was not isolated
and is not attributed to this cache change. Decode shows a small observed
gain, while prefill and combined inference time are effectively flat/slightly
worse in this one run. The concrete retained result is fewer GPU packing
dispatches without extra allocation; no overall confidence claim is made.

Eight shared-input experts now reuse packing 15 times instead of 8. With
24 linear products, that means 9 pack dispatches instead of 16. Measured
production counters show 23,040 reuses in
the candidate pass versus 12,288 in the saved
control. Cumulative warmup plus measured totals are 46,080 versus
24,576. These are existing runtime counters, not device-timeline captures.

All 82 focused cases passed. New tests exercise different vector offsets,
Q8_0/Q4_K layouts, an IQ3_S retained input, and valid chained width changes
at counts 1, 2, 4, 17 and 128. Interleaved results match isolated GPU products
bit-for-bit in 52,752 output comparisons across 61 successful cases. Twenty
cancelled runs preserve output guards and are followed by fresh successful
runs. Five malformed unchained-width cases remain rejected. A 128-by-16,384
input needing 2,359,296 bytes uses the original region instead of losing
capacity. The independent mixture fixture also checks exact output and all
15 reuses at five batch counts, including different shares per token.

All 254 original fixtures and the protected CPU integer kernel remain
unchanged. No numerical tolerance changed. Matching generation is not a new
independent full-model conformance suite. No fresh CPU, 16K/32K, full-release
or autonomous coding benchmark is claimed. Process RSS excludes some driver
allocations. See [the evidence](inkling2-vulkan-packing-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-packing/).
