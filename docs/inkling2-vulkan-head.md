# Native 128-wide Vulkan relative attention

Inkling's batched relative attention can use a fixed 128-wide compilation of
the existing packed kernel. It keeps IQ3_S weights, Q4T and three loops.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 16.10 | 16.98 |
| Decode, tok/s | 3.54 | 3.51 |
| Prefill plus decode, s | 145.267 | 138.869 |
| Reported loading, s | 9.895 | 9.598 |

The observed changes are +5.5% prefill and
-0.8% decode. Both outputs have digest `9977ef59adbab3e1`.
This is one measured candidate pass after the existing internal warmup,
compared with the saved four-query projection result. The control was not
rerun. Both use eight threads, batch 128, integer activations, context 2304,
a 12 GiB device budget and 20 GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. No confidence interval is claimed.
The existing phase accounting reports 57.514 s of attention in the saved control
and 50.800 s in the candidate. This includes host work as well as device execution;
no extra device-timeline pass was run.
The single-token pipeline is unchanged for Inkling; its observed decode-rate
difference does not establish a separate decode optimization.

The generic kernel reserves 256 query coordinates per row and four private
value components per lane. The fixed variant reserves 128 coordinates and
two value components, retaining the same mathematical loops, relative bias,
softmax sinks, masking, chronological folds and output layout. Declared shared
workspace falls from 14 KiB to 10 KiB per workgroup. Compile-time relative mode
also lets the driver eliminate unused non-relative query-transform scratch.
Driver register counts and occupancy were not measured.

Selection requires valid relative metadata, query/value widths exactly 128,
more than one workgroup row and an available optional pipeline. Direct and
recorded dispatch use the same selector. Plain, generic and single-row paths
remain available. Existing native module/pipeline ownership handles creation
and cleanup. No persistent tensor buffer or floating weight expansion is
added, and all 164 previous SPIR-V variants remain byte-identical.

All 80 focused registered checks passed. The expanded test compares 278,016
values against retained single-row execution at counts 2/3/7/8/9/17/128,
origins 0/97 and windows 0/65, with 257 cached cells and three GQA heads. Causal
cases compare every row; noncausal cases compare the final row because its
asking position agrees with the single-query control. The maximum absolute
difference is 9.53674e-7, within the unchanged 1e-6 bound. Different window/tile
folds need not be bit-identical. Recorded and direct batches match exactly;
output tails remain untouched. The prior scalar equation and 1,536 existing
comparisons pass. Live GDB inspection confirms the new module and pipeline.
The protected CPU integer kernel and 254 original fixture files are unchanged.
Release binaries have no compiler coverage/profile runtime symbols.

A test-only metadata-address typo initially stopped the expanded fixture
before the new kernel. It was corrected before qualification or timing;
no mathematical acceptance bound changed.

The matching generation digest supplements focused checks; it is not a new
independent full-checkpoint conformance run. Optional checkpoint tests retain
their existing environment requirements. CPU remains the prior recommendation;
no fresh CPU, 16K/32K, full-release or autonomous coding benchmark is claimed.
Process RSS excludes some driver allocations on the shared-memory GPU.
See [the evidence](inkling2-vulkan-head-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-head/).
