# Native Vulkan relative-coefficient cache

Status: not selected; previous qualified source and binaries restored.
IQ3_S weights, Q4T and three-loop execution are preserved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 16.98 | 16.81 |
| Decode, tok/s | 3.51 | 3.51 |
| Prefill plus decode, s | 138.869 | 140.081 |
| Reported loading, s | 9.598 | 51.145 |

Observed rate differences are -1.0% prefill and
+0.0% decode. Both outputs have digest `9977ef59adbab3e1`.
This is one measured candidate pass after the existing internal warmup,
compared with the saved fixed-head attention result. The control was not
rerun. Both use eight threads, batch 128, integer activations, context 2304,
a 12 GiB device budget and a 20 GiB process scope with swap disabled.
Repacking, drafting and timeline capture are off. No confidence interval or
repeatability claim is made. The selection policy requires more than 1%
observed prefill improvement and lower prefill-plus-decode time; it is not
a statistical test. Inkling single-token decode uses its unchanged kernel.
Existing phase accounting reports 50.800 s of attention
in the control and 52.072 s in the candidate. This includes
host work as well as GPU execution; no extra timeline pass was started.

The experiment extended the optional 128-wide variant to share each
row's query-side relative coefficients and sink across cached positions.
For widths up to 16, the workgroup loads them once before the existing
query-load barrier. Wider vectors keep the original buffer loop. The
cache-width check sits outside the ordered coefficient loop. Products,
separate precise multiply/add operations, score/value folds, masking,
sinks and cache offsets keep their existing semantics.

The bounded cache adds 544 bytes of shared memory per workgroup, bringing the
source-declared shared workspace from 10,240 to 10,784 bytes. It adds no barrier,
persistent tensor buffer, host/device transfer or floating weight expansion.
No host API or module/pipeline lifecycle change is required. All 164 other
SPIR-V variants remain byte-identical. Driver register usage and occupancy
were not measured.

All 80 focused registered checks passed on the final candidate. The expanded test
compares 834,048 values against retained single-row execution with relative
widths 2/16/17, counts 2/3/7/8/9/17/128, origins 0/97, windows 0/65 and 257 cached
cells with three GQA heads. Causal cases compare every row; noncausal cases
compare the final row because its asking position agrees with the control.
The maximum difference is 9.53674e-7 within the unchanged 1e-6 bound. Recorded
and direct batches are bit-identical, and target tails remain untouched.
The original scalar equation and 1,536 comparisons also pass. Live GDB reads
confirm native pipelines and relative headers below, at and above the cache
limit. The protected CPU integer kernel and 254 original fixture files are
unchanged; native release binaries have no compiler coverage/profile runtime.

A matching generation digest supplements these focused checks; it is not a
new independent full-checkpoint conformance run. Optional checkpoint tests
retain their existing environment requirements. No fresh CPU comparison,
16K/32K, full-release or autonomous coding benchmark is claimed. CPU remains
the prior recommendation. Process RSS excludes some driver allocations on
this shared-memory GPU.

The previous source and native binaries are restored. Checksums for all
1,152 task-start source/fixture inputs match, and the restored GPU attention
regression passes. The canonical selected result remains unchanged.

See [the evidence](inkling2-vulkan-relative-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-relative/).
