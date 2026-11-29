# Deferred DSpark context and Q4T value tiling: rejected experiments

Both candidates passed focused correctness checks but showed no speed gain.
The preceding native inference source and profiled binaries were restored.
GSQ-RCO IQ3_S weights, Q4T cache and three loops remain selected. This campaign
adds measurement evidence; it does not add a production runtime capability.

## Full-checkpoint DSpark comparison

The candidate queued accepted target features during timed drafting pauses,
then projected drafter context in a batch before proposals resumed. It retained
feature capture to avoid replaying the target model. Paused single-token target
evaluation used the scalar path without an all-position logit buffer. A bounded
128-token queue added 4.5 MiB at the actual embedding width, included in the
session memory plan. Rewind truncated queued rows; reset and close cleared them.

The full-model comparison used the same officially rendered 4K repository
prompt, 8 CPU workers, batch 128, integer activations, no repacking and Q4T.
The paired DSpark Q8_0 drafter remained loaded during the plain control. One
session performed priming followed by three 64-token replies. The process
scope allowed 20 GiB with swap disabled; existing engine/session limits were
24 GiB. Both controlled release builds used PGO off, so old source-specific
profiles were not applied to changed code. The earlier profiled build was
preserved and restored afterward.

| Setting | Previous source, tok/s | Deferred candidate, tok/s |
| --- | ---: | ---: |
| Cold 4K prefill | 23.577 | 22.661 |
| Plain decode | 6.842 | 6.805 |
| First DSpark reply | 5.973 | 5.924 |
| Repeated DSpark reply | 5.839 | 5.819 |

The three replies had identical output digests and token counts between builds.
Both runs proposed/accepted 91/52 tokens on the first DSpark reply and 42/18 on
the repeated reply. Neither restored a retained pause decision at request entry;
this is an end-to-end timed-policy comparison, not an isolated measurement of
an entire request forced to remain paused. The candidate did not establish a
speed benefit, so its queue, public methods and generation changes were removed.

Whole-sequence elapsed time was 208.73 s before and 215.95 s for the candidate.
These are single measurements, not estimates of repeatability. They do not
establish a separate compiler-profile effect or a comparison against the
preceding profiled rates in [the earlier report](inkling2-four-next.md).

## Bounded Q4T attention comparison

The second candidate accumulated eight chronological cached positions for a
single query and its three grouped heads. Six vectors retained accumulators
while packed values were decoded sixteen channels at a time. Cache decoding,
probability rounding, chronological accumulation and separate multiplication
and addition were preserved. Persistent cache precision stayed Q4T, and the
existing eight-query prompt path stayed unchanged.

The comparison used one frozen executable with only its experimental value-tile
setting changed. A synthetic D=128 Q8_0 model processed an 8,192-token prompt
and generated 128 tokens on one CPU worker. Only the synthetic model's context
limit metadata was extended; tensor bytes were unchanged. Each configuration
was measured once, without a warmup rerun.

| Synthetic operator workload | Existing accumulation, tok/s | Eight-position tile, tok/s |
| --- | ---: | ---: |
| Prefill | 224.15 | 221.70 |
| Decode | 97.66 | 92.47 |

Outputs matched exactly. Decode was 5.3% slower, so the kernel and diagnostic
setting were removed from production. These synthetic rates are not IQ3_S
checkpoint rates. No additional full-checkpoint timing was needed to reject
the slower candidate.

## Verification and retained evidence

All 80 focused candidate checks passed, including CPU/Vulkan regression cases.
Deferred injection matched independent tiny DSpark proposals and logits after
rewind and cancelled flush. A forced pause/resume preserved target generation.
Exact D=128 comparisons covered tiled decode and tails. Numerical tolerances
and independent golden fixtures were unchanged.

After rejection, every original source, resource, build and test hash matched
the saved starting manifest. Both production executable hashes were restored;
all 254 original Inkling fixture files and the protected quantization kernel
were unchanged. Existing qualification for that identical selected baseline
remains applicable; it was not rerun. No full release verification is claimed.

[Structured evidence](inkling2-pause-attention-evidence.json) and the
[experiment bundle](../artifacts/inkling2/pause-attention/README.md) preserve
commands, raw logs, compiler settings, qualification and the rejected patch.
