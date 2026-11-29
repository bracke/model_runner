# Fewer probes after a clear DSpark win

The native PGO-enabled DSpark run measured **15.58 → 15.97 tok/s decode**,
an observed +2.50%. The candidate is retained.

| Measurement | Saved PGO control | Candidate |
|---|---:|---:|
| Decode tok/s | 15.58 | 15.97 |
| Prefill tok/s | 26.58 | 26.53 |
| Proposed / accepted | 434 / 434 | 441 / 441 |
| Generation, seconds | 32.870 | 32.062 |

Both process 2,048 prompt tokens and generate 512 tokens with identical output
digest `ef944d4b056d2325`. Same IQ3_S target, Q8_0 DSpark, int8 arithmetic,
Q4T KV, three loops, eight workers, batch 128, context 2,688, seven proposals,
no repack or prefix caching, one warmup and one measured pass, 20 GiB scope and
swap disabled. Existing host-idle checks remain. No other model, test or build
job ran concurrently. This is one new run against a saved control, not a
repeatability estimate. The repeated-text prompt is favorable to DSpark and
must not be substituted for arbitrary coding or `/work` throughput. Prefill is
unchanged; its timing difference is not claimed as a policy improvement.

The existing generator still measures the first drafted stretch against four
plain steps. A native DSpark win of at least 1.5x, with positive timing and
sample counts, keeps drafting for 256 tokens before the existing resampling
window, instead of 96. Weak wins, missing/zero durations, lookup and other model
sources retain their original hold. Plain wins retain the existing 256-token
minimum and doubling/cap behavior. The longer successful hold can delay
recognizing a later slowdown by up to 160 held tokens; it is bounded, and every
proposal remains target-verified. Sampling, acceptance, deadlines, cancellation,
model loops, KV layout, prefix pairing and memo lifecycle are unchanged.

A controlled-clock AUnit case runs the real native verifier with independently
retained tiny weights through four timing scenarios: clear win, weak win,
zero-duration draft timing and a later slowdown. Every case preserves exact
undrafted output and paired committed tokens. Clear wins perform fewer plain
probes; zero timing does not extend the hold, and a later slowdown is detected
and returns to plain decoding. All 97 focused CPU/Vulkan, generation and agent
checks pass. Existing fixture files, tolerance limits and protected integer
kernels remain unchanged.

PGO remains enabled with the same fresh decoder/CPU profiles as v37. Only the
unprofiled generation body and tests changed, so no profile regeneration was
needed. Final compiler flags retain profile use, with no training counters in
the executable. Q4T memory savings and all previous optimizations remain. No
full release or new full-checkpoint independent conformance run is claimed.

[Structured evidence](inkling2-dspark-winning-evidence.json) and
[prompt, patch, hashes, commands and logs](../artifacts/inkling2/dspark-winning/)
retain the result. Executables and model weights are excluded.
