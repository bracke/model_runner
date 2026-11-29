# Learned prefix checkpoints and hashed drafting retry intervals

This campaign keeps the GSQ-RCO IQ3_S weights, Q4T cache, fixed three loops and
existing native CPU/Vulkan kernels. It changes generation policy and extends
the existing native benchmark tool. Both changes are selected after matched
measurements and all 80 focused candidate checks passed.

## Checkpoint placement after a deep edit

The existing prompt checkpoints are placed 32 and 96 tokens before the prompt
ends. An edit preceding both may reconstruct the shared prefix. The candidate
recognizes that reconstruction using the existing replay counter and retains
its completed shared boundary in the existing fallback slot. Prefill does not
overwrite that boundary with another tail checkpoint. Subsequent deep edits
which can restore an earlier boundary keep it rather than unnecessarily moving
it forward. The ordinary template checkpoint remains in its existing slot.

This uses the same four bounded cache-state slots. Weight ownership, logical
layer state and KV precision are unchanged. Existing rewind validation still
requires local KV history to reach the checkpoint; eviction or a still-earlier
edit can require reconstruction. Only a successfully reconstructed prefix can supply the new boundary. Fresh prompts and other architectures retain their paths.

The regression changes a 193-token prompt before both tail checkpoints, then
makes nearby edits. It requires reconstruction counts of 80, then 1 and 3,
and compares continuation logits exactly with a fresh run under exact and Q4T
cache settings. Existing shallow-edit and ordinary generation checks remain.

## Bounded hashed drafting pauses

For optional hashed context drafting on Inkling, a timed loss starts a 256-token
plain interval instead of 64. A restored partial interval does not shorten the
next hashed backoff below that minimum. Existing doubling and the 1,024-token
maximum remain. DSpark and other architectures retain their intervals.

Remaining pause tokens persist through the existing source-specific memo and
expire normally. Fresh prefixes discard stale decisions. Seeded sampled runs
still ignore timing decisions. Generation correctness is unchanged: the native
target verifier and sampler remain authoritative. The tradeoff is waiting
longer before discovering that hashed proposals have become profitable again;
this optional mode is not enabled by default.

## Native measurement method

`tests speed --full-turns --turns DIR` treats each numbered file as a complete
prompt in one retained target session. It reports reconstruction separately
from new-token prefill and tracks first emitted text. Normal `--turns` still
appends files. `--full-turns` requires a turn directory and rejects combination
with `--compare-drafts`.

The prefix case uses the existing officially rendered 2K Ada repository prompt
and successive edits about 290 tokens before its end. Plain generation avoids
auxiliary draft-session resynchronization. The first changed prefix has 1,758
shared tokens, followed by a prompt sharing 1,760. Each case generates one
token; first emitted text and reconstruction counts matter here, rather than
claiming a representative decode rate from one token.

An initial mixed-mode pilot was stopped because returning to DSpark after a
plain edit resets the target when auxiliary context differs. Those partial
rows are diagnostic evidence, not a controlled checkpoint speed comparison.
The corrected configuration uses only plain full-prompt turns.

Both controlled builds use the same release settings with PGO off. The saved
profiles failed source-location checks during rebuilding and are not forced
onto either executable. Each configuration is measured once, without another
build or test running. Full checkpoints, tool permissions and independent
fixtures remain unchanged.

## Results and selection

The two valid prefix runs used identical release flags with PGO off and the
same three full prompts. Each generated one token with matching output digests.

| Prefix case | Reconstructed tokens before / after | First emitted text before / after |
| --- | ---: | ---: |
| Initial 2K prompt | 0 / 0 | 82.51 s / 82.20 s |
| First deep edit | 1,758 / 1,758 | 78.14 s / 77.93 s |
| Nearby following edit | 1,760 / 2 | 78.77 s / 13.37 s |

The following edit reduced first emitted text latency by 83.0%. Its unchanged
suffix still needs native evaluation. Initial prefill was 24.866 versus 24.957
tok/s; the new checkpoint saves reconstruction work rather than accelerating
the tensor kernels. This is a 2K result, not a new 16K/32K measurement.

The matched 4K control and candidate each performed eight turns in one session:
priming, plain, two DSpark replies and four optional hashed replies. Each
non-priming reply generated the same 64 tokens and output digest. Initial
prefill was 23.469 versus 23.425 tok/s, and plain decode 6.872 versus 6.811 tok/s.
No general plain-decode improvement is claimed.

| Hashed reply | Control, tok/s | Candidate, tok/s | Proposed / accepted, control → candidate |
| --- | ---: | ---: | --- |
| First | 5.380 | 5.338 | 64 / 7 → 64 / 7 |
| Next | 6.967 | 6.713 | 0 / 0 → 0 / 0 |
| Old pause would expire | 5.396 | 6.913 | 64 / 7 → 0 / 0 |
| Following | 6.917 | 6.822 | 0 / 0 → 0 / 0 |

The interval change avoided one failed 64-token draft. Across the four hashed
replies, aggregate decode was approximately 6.067 versus 6.374 tok/s, a 5.1%
gain in this single paired sequence. The retry-affected reply improved 28.1%.
The initial expensive probe remains necessary, and longer pauses can miss a
new opportunity for profitable drafting until the bounded interval expires.
These are single measurements; no estimate of repeatability is claimed.

All 80 focused checks passed, including existing independent numerical fixtures
and CPU/Vulkan regression cases. New assertions cover deep edits, exact fresh
continuation logits, ordinary prompt growth, long pause budgets, expiration,
fresh-prefix invalidation and seeded sampling. The new deep-boundary regression
fails on the old implementation at its intended invariant.

Only `Model_Runner.Generation` changed in production source. Decoder, backend,
attention, quantization and tokenizer source hashes match the starting build.
All 254 original Inkling fixture files and the protected quantization kernel
are unchanged. No additional checkpoint slot, weight copy or persistent buffer
is introduced. All measurements stayed within the 20 GiB process scope; peak
resident memory was 10.858 GiB. The usual session plans and limits apply.

The current root executable, test tool and no-adapter probe are built with PGO
off and contain no profile-generation runtime symbols. Saved profiles and old
executables remain archived; they were not forced past compiler mismatches.
No full release suite or new independent full-checkpoint conformance run is
claimed. Full-model comparisons demonstrate output consistency, while existing
independent fixtures continue to provide numerical conformance coverage.

[Structured evidence](inkling2-prefix-retry-evidence.json) and the
[recovery bundle](../artifacts/inkling2/prefix-retry/README.md) retain commands,
raw logs, compiler switches, source/binary hashes, the candidate patch,
qualification and the stopped mixed-mode pilot.
