> **Decision superseded:** The positive measured probe change has been restored, with uncertainty recorded separately. See [current restoration](inkling2-dspark-probe-restored.md). The report below preserves the initial decision.

# DSpark probe experiment and final-block budget fix

The probe-shortcut trial measured **15.97 → 16.03 tok/s decode**,
only +0.38% in one measured pass after warmup.
That is inconclusive, so the new probe-timing heuristic was removed.
The independently useful native output-budget cap is retained.

| Trial measurement | Saved PGO control | Experimental candidate |
|---|---:|---:|
| Decode tok/s | 15.97 | 16.03 |
| Prefill tok/s | 26.53 | 26.74 |
| Proposed / accepted | 441 / 441 | 444 / 444 |
| Generation, seconds | 32.062 | 31.932 |

Both read 2,048 prompt tokens and generate 512 tokens with identical output
digest `ef944d4b056d2325`. Same IQ3_S target, Q8_0 DSpark, int8 arithmetic,
Q4T KV, three loops, eight workers, batch 128, context 2,688, seven requested
proposals, no repack or prefix caching, one warmup and one measured pass,
20 GiB scope and swap disabled. Existing host-idle checks remain. No other
model, test or build job ran concurrently. Prefill code is unchanged; its
variation is not an optimization result. The repeated-text workload is
favorable to DSpark and does not establish coding-task throughput.

The rejected candidate allowed a native probe to finish after two consecutive
positive plain per-token timings agreed within 10%, with a measured draft
speed advantage of at least 1.5x. Controlled-clock tests passed for stable,
weak, missing, later-slowdown and noisy timing cases. All 97 focused checks
passed, but the throughput evidence did not justify retaining the additional
policy state. The preceding v38 four-step probing, bounded winning interval
and loss backoff are restored unchanged. All prior speed work remains.

The installed change caps a native DSpark proposal block to the output tokens
still requested before it proposes or verifies them. A final block no longer
performs work for, or commits, tokens beyond that budget. In particular, a
one-token reply makes no draft proposals. Existing context capacity guards
remain. This also protects retained session prefixes at short output limits.

Regressions compare greedy plain and native DSpark generation for output
limits one through seven, check the maximum proposal-work bound and assert
that both paired sessions end exactly at prompt length plus returned tokens.
The existing four controlled timing scenarios also assert exact final session
positions. The cap-only release passes all 97 focused CPU/Vulkan, generation
and agent checks. Fixture payloads, numerical tolerances, protected kernels,
weight formats, model loops and cache formats are unchanged.

**The cap-only executable was not separately timed.** The experimental
16.03 tok/s result belongs to the rejected combined candidate;
the last retained measured control remains 15.97 tok/s.
No additional model benchmark was run after removing the unproven heuristic.
PGO remains enabled using the same source-matched decoder/CPU profiles; only
unprofiled generation and tests changed. Final binaries contain no training
counters. Q4T memory savings and all earlier optimizations remain. No full
release or new full-checkpoint independent conformance claim is made.

[Structured evidence](inkling2-dspark-probe-samples-evidence.json) and
[prompt, rejected/retained patches, hashes, commands and logs](../artifacts/inkling2/dspark-probe-samples/)
retain the experiment. Checkpoints and executables are excluded.
