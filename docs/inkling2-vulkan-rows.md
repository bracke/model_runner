# One-row native Vulkan relative attention

The native IQ3_S/Q4T Vulkan decoder uses a fixed one-row packed-attention
compilation when its existing dispatch has one query/head row. All 162 original
SPIR-V variants stay byte-identical. IQ3_S weights, Q4T cache, three loops,
context limit, expert residency and execution geometry are preserved.

## Measured comparison

| Same 2048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 12.60 | 12.57 |
| Decode, tok/s | 3.35 | 3.47 |
| Measured prefill plus decode, s | 181.634 | 181.387 |
| Reported model loading, s | 13.704 | 10.197 |

The single-sample changes are -0.2% prefill and
+3.6% decode. Both produced digest `9977ef59adbab3e1`.
The control is the saved previous resident-expert measurement; it was not run
again. The candidate uses one internal warmup and one measured pass. Both
have eight threads, batch 128, integer activations, context 2304, no repacking,
no drafting, a 12 GiB device budget and the existing 20 GiB process scope with
swap disabled. Timeline capture is off, so no extra campaign is triggered.
This establishes one observed comparison, without confidence intervals.

## Implementation

Inkling's group of three heads currently dispatches one head per workgroup.
The generic packed kernel reserves eight rows and runs reductions for all
eight. The fixed compilation bounds those arrays and loops to one row while
retaining the per-row arithmetic and all cached positions. Source-declared
workgroup shared arrays shrink from 14 KiB to 1.75 KiB. Actual driver register
counts and occupancy are not claimed.

The engine selects the optional pipeline only for relative attention with
`Queries*Bundle=1` and subgroup packing. The same guard applies to direct
attention and recorded sequences. Other dispatches retain their original
compiled kernels. Module and pipeline creation, failure fallback and cleanup
use the existing device engine. No persistent tensor workspace, weight
expansion, KV sharing or external model runtime is added.

A Vulkan specialization-constant prototype failed the unchanged independent
scalar equation before model benchmarking and was removed. The retained
fixed shader passes that equation and keeps every original SPIR-V byte.
No numerical acceptance bound or original fixture was changed.

## Verification and limits

All 80 focused registered AUnit checks passed. The expanded packed relative
attention test covers nonzero 128-wide keys/values, three grouped heads,
129 cached positions, multiple tiles and partial tiles, global/local windows,
shifted origins, direct calls and recorded sequences. All 1,536 comparison
values match generic eight-row results bit-for-bit. The original absolute
`1e-6` bound is unchanged. A debugger-only check records a non-null distinct
one-row pipeline on valid relative-attention call shapes with subgroup
packing enabled. The protected CPU integer kernel and 254 original fixtures
are unchanged, and production binaries contain no profile-generation runtime.

Optional external-checkpoint suites require their existing environment
settings. No new full-checkpoint independent conformance, coding-quality
benchmark or full release-gate run is claimed. CPU remains the recommended
backend based on its previous evidence; it was not measured again here.
Reported process RSS does not account for all shared-memory driver allocations.

See [the evidence](inkling2-vulkan-rows-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-rows/).
