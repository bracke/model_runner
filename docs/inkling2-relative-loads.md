# Contiguous relative-bias loads

Native CPU inference with IQ3_S weights and Q4T measured
**23.42 → 24.04 tok/s prefill**
on one fresh 4,096-token code prompt per build. Both generated 64 tokens with
the same output digest. Drafting was off; fixed three-loop execution, eight
workers, batch 128, context 4,352, int8 arithmetic and no repacking were retained.

| Full-model measurement | Control | Candidate |
|---|---:|---:|
| Prefill tok/s | 23.416 | 24.043 |
| Decode tok/s | 6.750 | 6.786 |
| Attention phase, prefill plus decode seconds | 51.328 | 47.239 |
| First text, seconds | 175.070 | 170.522 |
| Peak process RSS, GiB | 10.127 | 10.133 |

The observed prefill change is 2.68%. This is a single control/candidate
pair in that order, not a repeatability estimate. The existing turn-file mode
executes one fresh session per build without an automatic warmup or diagnostic
rerun. There is no prompt reuse. Both arms use the same pinned prompt hash and
checkpoint; no build, test or other model job ran during either measurement.
Each process ran under a 22 GiB scope with swap disabled.
Scope peaks count cgroup-charged pages and can omit already-shared mapped weights;
the table reports peak process RSS separately.

The existing relative-score operator now handles full eight-position tiles at
relative width 16 by loading complete row halves and transposing in registers.
It preserves all sixteen channel multiplies and adds in the original binary32
order; no FMA contraction or approximation is introduced. Partial relative
windows retain masked gathers. Other widths, dimensions and unsupported hosts
retain their existing behavior. There are no new persistent or temporary tensor
allocations, weight copies, cache layouts or backend abstractions.

The same test driver measured the relative-score component at
141.9M → 672.4M tok/s.
Those units count eight scored positions per call and must not be presented as
model generation throughput. Both component checksums match. Exact scalar-oracle
checks now include width 16 as well as 1, 4, 8 and 32, full and partial extents,
nonzero array bounds and malformed calls that must not write output.

All 96 focused native CPU/Vulkan, sampler, generation and agent regression cases
passed. Existing independent Inkling fixtures, protected integer kernels and
shader inputs are unchanged. The prior native DSpark retry improvement and all
other v34 optimizations remain. No new full release or full-checkpoint independent
conformance result is claimed. DSpark, tool tasks, Vulkan and 16K/32K performance
were not remeasured for this CPU kernel change.

[Machine-readable evidence](inkling2-relative-loads-evidence.json) and
[commands, source patches, prompt, hashes and logs](../artifacts/inkling2/relative-loads/)
retain the comparison. Model weights and executables remain outside the portable
artifact bundle.
