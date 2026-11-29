# Restored guarded DSpark probe optimization

The guarded probe optimization is restored, keeping the observed
**15.97 → 16.03 tok/s decode** result
(+0.38%). The output-budget fix, all earlier
speed work, PGO and Q4T remain.

The project retention preference is to keep positive measured gains, including
small ones, after correctness and resource checks. Measurement uncertainty is
reported separately. This saved single-pass result is retained under that
preference; it is not presented as a repeatability estimate. No additional
model benchmark was run for restoration.

The restored native policy can finish a plain-decoding probe after two
consecutive positive per-token timings agree within 10%, provided the measured
DSpark speed margin is at least 1.5x. The four-step maximum, weak/loss/missing
signal behavior and bounded slowdown checks remain. Final proposal blocks stay
capped to the remaining output budget, including zero proposals for a one-token
reply. Sampling and target verification are unchanged.

All production-source hashes match the saved measured candidate. The only
source difference is additional test coverage. The rebuilt executables pass
all 97 focused CPU/Vulkan, generation and agent checks, including five
controlled-clock scenarios, one- through seven-token output budgets, greedy
output parity and exact paired-session positions. All newer budget regressions
remain. Source-matched decoder/CPU PGO profiles and protected integer kernels
are unchanged, and the final executable contains no training counters.

The 16.03 tok/s figure comes from the saved benchmark driver:
2,048 repeated-text prompt tokens, 512 generated tokens, seven proposals,
IQ3_S target, Q8_0 DSpark, Q4T, int8, eight workers, batch 128, context 2688,
three loops, no repacking or prefix cache, one warmup and one measured pass.
Its output digest matches and all 444 proposals were accepted.
The rebuilt executable has not been separately timed. No new real-task,
Vulkan throughput, full release or independent full-checkpoint result is claimed.

[Evidence](inkling2-dspark-probe-restored-evidence.json) and
[patch, hashes, commands and validation logs](../artifacts/inkling2/dspark-probe-restored/)
record the restoration. The earlier rejection decision is superseded; its
raw trial and interim budget-only build remain archived.
