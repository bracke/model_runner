# Native packed-attention subgroup weight exchange

Status: selected after the observed rate gain.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

Overall inference time is essentially unchanged: 134.617 versus 134.612 s.
The observed prefill gain and smaller workspace are retained; this single
run does not show a meaningful overall speedup.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.43 | 17.45 |
| Decode, tok/s | 3.73 | 3.71 |
| Prefill plus decode, s | 134.617 | 134.612 |
| Reported loading, s | 9.750 | 9.167 |

Observed changes are +0.1% prefill and
-0.5% decode. Both outputs have digest `9977ef59adbab3e1`.
One measured candidate pass follows the existing internal warmup, compared
with the saved small-block packed-dot result. The control was not rerun.
Both use eight threads, batch 128, integer activations, context 2304, a 12 GiB
device budget and a 20 GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. Correct observed gains have no minimum
percentage cutoff. Both rates and any tradeoff are reported; one run does
not establish repeatability. Existing attention phase accounting is
47.794 s versus 47.557 s, including
host and GPU execution. The one-row decode kernel is unchanged; its reported
rate difference does not demonstrate a direct shader improvement.

The new `SHUFFLE_WEIGHTS` variant removes the 2 KiB shared softmax-weight
tile and two barriers per tile. Each lane exchanges register values with
`subgroupShuffle`, retaining chronological value accumulation and all
floating-point operations. Subgroup invocation IDs explicitly index lanes.
Compilation requires one full 64-lane subgroup and fixed 128-wide keys and
values. Every lane owns two value components and reaches the exchange.

Selection additionally requires reported basic, arithmetic and shuffle
operations in compute shaders. The capability is retained in context and
identity and cleared on close; the accessor has GNATdoc. Unsupported and
Windows stubs remain false. All 167 prior shader variants stay byte-identical.
Lacking shuffle or refusing the new shader module selects the retained
single-subgroup shader; existing pipeline-failure fallback remains. No tensor
buffer, dispatch geometry, engine handle, cache layout or second runtime was
added. All previous GSQ optimizations remain.

All 81 focused registered checks passed. GDB confirms the candidate module
and required full subgroup width. With shuffle capability disabled under GDB,
the same binary loads the retained module. All 534,528 native output values
match exactly across 56 cases: batch counts 2, 3, 7, 8, 9, 17 and 128;
cache origins 0 and 97; global and 65-token local windows; causal and
noncausal attention. Existing independent-equation, single-row control,
recorded-versus-standalone and output-tail checks pass without tolerance
changes. All 254 original fixtures and the protected CPU integer kernel
remain unchanged.

Matching generation supplements focused checks; it is not a new independent
full-checkpoint conformance run. Optional checkpoint tests retain their existing
environment requirements. No fresh CPU, 16K/32K, full-release, Windows
cross-build or autonomous coding benchmark is claimed. Process RSS excludes
some driver allocations. See [the evidence](inkling2-vulkan-shuffle-evidence.json)
and [patch, compressed logs and methods](../artifacts/inkling2/vulkan-shuffle/).
