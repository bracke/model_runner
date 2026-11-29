# Native GSQ block metadata reuse

Status: selected after the observed rate gain.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.45 | 17.45 |
| Decode, tok/s | 3.71 | 3.74 |
| Prefill plus decode, s | 134.612 | 134.489 |
| Reported loading, s | 9.167 | 9.176 |

Observed changes are +0.0% prefill and
+0.8% decode. Both outputs have digest `9977ef59adbab3e1`.
One measured candidate pass follows the existing internal warmup, compared
with the saved attention lane-exchange result. The control was not rerun.
Both use eight threads, batch 128, integer activations, context 2304, a 12 GiB
device budget and a 20 GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. Correct observed gains have no minimum
percentage cutoff. Both rates and any tradeoff are reported; one run does
not establish repeatability. Existing feed-forward phase accounting is
38.857 s versus 38.684 s, including
host and GPU execution.

`PACKED_FACTORS` loads IQ3_S's four scale bytes together outside the eight
subgroups of each physical block, then extracts each original nibble. For
IQ3_XXS it reads the auxiliary word once per subgroup and passes the same
word to sign decoding and scale extraction. Small formats never read
this grid-only metadata. Integer products, factors and parity are identical;
scale conversion, FP32 FMA streams and final folds retain their order.

All 167 other shader variants stay byte-identical. The original scalar
shader, capability/failure fallback, subgroup attention and prior GSQ
improvements remain. No tensor buffer, dispatch geometry, memory allocation,
weight expansion, public API or second runtime was added.

All 81 focused registered checks passed. Scale extraction checks cover
1,572,864 factor positions from 196,608 word patterns: every low/high 16-bit
half and complementary mixed halves. The auxiliary checks exhaust all
16 scales and 128 sign fields for each of four lanes (8,192 cases), including
parity. All four scale-word alignments touch exactly the original containing
uint words, requiring no extra descriptor padding.

All 3,240 native fixture results match exactly: 810 baseline values and
2,430 values for shifted host buffers. The saved retained GSQ source matches
task start. Independent goldens, counts 1..9, all four formats and output
guards pass. Host offsets test native slice/cache handling; device placement
normalizes their bases. All 254 original fixtures and the protected CPU
integer kernel remain unchanged. No numerical acceptance bound changed.

Matching generation supplements focused checks; it is not a new independent
full-checkpoint conformance run. Optional checkpoint tests retain their
existing environment requirements. No fresh CPU, 16K/32K, full-release or
autonomous coding benchmark is claimed. Process RSS excludes some driver
allocations. See [the evidence](inkling2-vulkan-factors-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-factors/).
