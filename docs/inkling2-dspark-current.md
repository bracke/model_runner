# Current build on the earlier DSpark benchmark

The current native build measured **14.79 tok/s decode**, compared
with **16.59 tok/s** in the saved earlier baseline, using the same
2048-token prompt, 512 generated tokens and seven DSpark proposals.

| Measurement | Saved baseline | Current build |
|---|---:|---:|
| Prefill tok/s | 26.65 | 25.19 |
| Decode tok/s | 16.59 | 14.79 |
| Proposed / accepted tokens | 448 / 448 | 434 / 434 |
| Prompt evaluation, seconds | 76.848 | 81.296 |
| Generation, seconds | 30.856 | 34.621 |

The observed decode difference is -10.85%.
The prompt and output counts and output digest `ef944d4b056d2325` match the
baseline. The current build proposed and accepted 434 tokens, versus 448 in the
baseline. The current native DSpark policy periodically times four plain tokens
against drafted rounds; its smaller proposal count is consistent with those
probes. No per-round timing trace was collected. Both use native CPU inference,
IQ3_S target weights, Q8_0 DSpark weights, int8 arithmetic, Q4T KV, three loops,
eight workers, batch 128, context 2,688, no weight repacking and prefix caching
disabled. The historical CLI arguments are preserved, including `--repeats 1`:
the existing benchmark executes one warmup followed by one measured pass.
The same 20 GiB process scope and swap-disabled policy are used. No build,
test or other model job ran concurrently. Existing host-idle checks remain.

This is one current-build result against a saved earlier result, not a fresh
paired timing estimate. The build and its native defaults have changed since
the historical run; this is an evaluation of the current build as a whole.
The older build used profile-guided optimization (PGO), while the current
build has PGO disabled: its saved profiles were rejected by compiler
source-location checks. The same CLI command therefore does not establish a
comparison with identical compiler optimization or drafting policy. This single
run cannot separate those effects from other source or host variation.
The current result is below the saved 16.59 tok/s; that rate has not been
reproduced on the current build.

The synthetic prompt is repeated text, and all DSpark proposals are accepted.
It should not be used as the expected throughput for arbitrary code generation
or tool-heavy `/work` sessions. The recent 7.04 tok/s result used a different
4K/64 code workload with drafting disabled, so it is a separate measurement.

Peak process RSS was 4.042 GiB. The model retains
IQ3_S weights and Q4T state. Process RSS and cgroup accounting are distinct;
the latter may omit already-shared mapped weights.

An initial reporting check required the old proposal count and therefore
flagged the completed run. That was overly strict for the current adaptive
policy. The raw diagnostic is retained; the result was reclassified as a valid
measurement with identical output and different proposal counts, without an
inference rerun.

No inference source or build configuration changed for this measurement.
The current executable and all 1152 compiled-input hashes
match the v36 manifest. That build's existing 96-case focused
qualification remains applicable; tests were not rerun merely for timing.

[Structured evidence](inkling2-dspark-current-evidence.json) and
[command, prompt, hashes, logs and runner](../artifacts/inkling2/dspark-current-confirm/)
retain the result. Checkpoints and executables are excluded from the portable
bundle.
