# Cached Vulkan activation sums: not selected

Caching exact activation correction sums did not improve the measured native
Inkling run. The previous qualified GPU source and binaries have been restored.
IQ3_S weights, Q4T and three loops are preserved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Experiment |
| --- | ---: | ---: |
| Prefill, tok/s | 16.10 | 16.03 |
| Decode, tok/s | 3.54 | 3.51 |
| Prefill plus decode, s | 145.267 | 145.984 |
| Reported loading, s | 9.895 | 10.112 |

Both outputs have digest `9977ef59adbab3e1`. This is one measured candidate pass
following the existing internal warmup, compared with the saved previous GPU
measurement. The control was not rerun. Differences are -0.43%
prefill and -0.85% decode; they are too small to establish
a regression without repeated measurements, and offer no evidence of a gain.
No extra performance run was started.

Both configurations use eight threads, batch 128, integer activations,
context 2304, a 12 GiB device budget and a 20 GiB process scope with swap
disabled. Repacking, drafting and timeline capture are off. CPU remains the
prior recommendation; it was not timed again.

The experiment packed sixteen exact signed 12-bit sums of sixteen activation
codes into six existing duplicate-scale words per 256-code block, preserving
the first scale and buffer offsets. Q4_K/Q5_K/Q6_K single-query and four-query
kernels read those sums instead of recomputing integer correction terms for
every weight row. No tensor buffer growth or floating weight expansion was
needed. A layout-validity flag protected input reuse across GSQ/K consumers.
All 164 original SPIR-V variants remained byte-identical.

The corrected candidate passed all 80 focused registered checks and exact
scalar comparisons across five formats, counts 1..17 and tile boundaries to
128, 2/10 matrix rows, extreme scales, untouched tails and mixed-format reuse.
Another 2,448 exact comparisons isolated minimum coefficients. The compact
encoding passed 65,536 position/value cases and 1,048,576 decoded-value checks.
The protected CPU integer kernel and all 254 original fixture files stayed
unchanged. GDB confirmed live cached-sum pipeline handles.

An initial constant-folded packer precision branch caused a two-ULP Q5_K
mismatch. Restoring the original dynamic branch fixed the exact comparisons
before timing. No tolerance was relaxed. Correctness alone did not justify
keeping an optimization without a measured benefit.

The rejected patch, logs, exact build manifests and reproducible methods are
retained in [the experiment artifacts](../artifacts/inkling2/vulkan-sums/).
[Restoration evidence](../artifacts/inkling2/vulkan-sums/restoration.json)
checks every task-start source/fixture hash and both restored native binaries.
The canonical selected evidence and previous performance result are unchanged.
See [the machine-readable report](inkling2-vulkan-sums-evidence.json).

These focused tests and a matching generation digest are not a new independent
full-checkpoint conformance suite. Optional checkpoint tests retain their
existing environment requirements. No full release, 16K/32K, comparative CPU
or autonomous coding benchmark is claimed.
