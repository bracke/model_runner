# Prefix restoration, Q4T tiling, draft costs and coding profiles

This campaign extends the existing native Ada engine with IQ3_S weights, Q4T
cache and the fixed three-loop checkpoint. It follows the repository-prompt
results in [the preceding comparison](inkling2-ngram-vulkan.md). Existing
checkpoint files, reference fixtures and the protected quantization kernel are
unchanged.

## Prefix restoration

Generation now retains an earlier Inkling checkpoint 64 tokens before its usual
conversation checkpoint. `Mark_Checkpoint` accepts an optional `Fallback`
argument. Slots zero and one retain these boundaries; slots two and three
rotate for evaluation rollback. This reuses the original four bounded slots:
weights and KV history are not copied into new snapshots. Reset and rewind
invalidate future boundaries, and restoration still checks KV reachability.
Edits preceding both retained checkpoints can still require reconstruction.

The existing expert-cache statistics now expose `Replayed_Tokens`, counting
successful token evaluations performed inside Inkling rewind. Logical prefix
reuse and actual reconstruction can therefore be distinguished. The counter
resets with the session, and an internal reset for full reconstruction preserves
its running total. Benchmark logs include it beside the existing work-plan
counters.

The regression encodes a 193-token synthetic prompt, repeats it, then edits it
47 tokens before its end. It requires the 146-token shared boundary to be
reached with exactly 49 tokens of replay, and compares the next logits with a
fresh run under exact and Q4T caches. The leading tokenizer token is included;
character counts are not used as token counts.

## Bounded Q4T query tile

The experimental sixteen-query path decodes a bounded eight-key tile and shares
it across sixteen prompt positions. Value conversion is also shared across
those positions. Scores, softmax and value accumulation retain the existing
order. The native D=128 fixture compares its logits exactly with eight-query
execution. Existing fixture generation defaults remain byte-identical; the test
helper's optional head width generates the additional shape in memory.

The default remains eight query positions. The experimental
`Query_Rows => 16` argument is passed explicitly to planning and session opening.
Planning and allocation use the same tile size. At 24 heads and 32K context,
sixteen rows require 24 MiB more score workspace; weight and Q4T cache storage
are unchanged. This setting is a diagnostic tuning control, not a new runtime
or architecture capability. Selection requires performance evidence.

## Timed drafting decisions

The engine already times drafted stretches against plain probes. Inkling now
retains the resulting pause decision in its existing per-session `Draft_Memo`,
keyed separately for DSpark and hashed context drafting. Reuse requires a
retained prefix and nearby prompt length; a fresh prefix clears the decision.
The remaining pause budget is carried across requests, and expiry allows
another probe. Next-token and non-Inkling policies retain their existing
behavior. Native DSpark also starts cost monitoring on short prompts rather
than requiring low acceptance first.

For hashed drafting, ordinary no-offer rounds provide the plain baseline. A
single long offered round can be costed instead of being discarded as the
warmup. This allows sparse, expensive failed drafts to influence the policy.
The target verifier, grammar and sampler still own every accepted token.
Seeded sampled runs do not restore clock-dependent decisions. The regression
checks that a retained pause makes no proposals and preserves greedy text,
while seeded sampling ignores that pause. Generation results report
`Reused_Draft_Policy` for auditing.

## Compiler profiles and verification

Fresh profiles are collected for both the decoder and CPU backend using nested
2K/4K repository edits and a compact 912-token tool-result excerpt, through plain, DSpark
and hashed generation. Training uses native inference only. Instrumented
training rates are not throughput evidence. Production binaries are rebuilt
with profile use and must contain no profile-generation runtime symbols.

All 80 focused instrumented checks passed, including independent numerical,
CPU/Vulkan and existing-architecture cases. The production build also passed the same 80 focused checks and contains no
profile-generation runtime symbols. Full release verification is outside this campaign.

The benchmark tool can repeat a draft mode after priming and a plain turn using
`--compare-drafts --repeat-draft-mode 1` (DSpark) or `2` (hashed), with `3` repeating both in one retained session. Numbered files
are complete identical prompts, allowing policy reuse to be observed without
changing input text. Mode 0 retains the original four-turn comparison. Unsupported
values or use without comparison mode are refused.

## Results and selection

The source and new compiler profiles are measured together. The protected
quantization kernel and all 254 original Inkling fixture files are unchanged.
Both complete native sequences produced the same output digests and generated
counts, under the same IQ3_S/Q4T, int8, no-repack settings. Peak resident memory
across the full-checkpoint measurements was 11.568 GiB within the 20 GiB scope.

The nested sequence took 313.980 s for the frozen preceding build and 248.606 s
for this build: 20.8% less elapsed time. The 4K priming turn's first emitted text
arrived after 166.706 s versus 98.159 s, a 41.1% reduction. The new diagnostic counted
exactly 50 target tokens reconstructed before that turn's new-token prefill.
These are measurements of 2K/4K prompts; the earlier 32K trial was not repeated,
and its previously observed 755 seconds must not be claimed as a newly measured
saving.

| Decode setting | Previous 2K, tok/s | Current 2K, tok/s | Previous 4K, tok/s | Current 4K, tok/s |
| --- | ---: | ---: | ---: | ---: |
| Plain | 7.175 | 7.104 | 6.781 | 6.915 |
| DSpark | 6.589 | 6.263 | 6.035 | 5.822 |
| Hashed | 5.945 | 6.024 | 5.303 | 5.380 |

The rates are mixed, so no general decode improvement or independent compiler-
profile speedup is claimed. The clear improvement is prefix preparation.

The synthetic D=128 attention test was slower with 16 queries: attention took
1.972 s versus 1.925 s with 8 queries, with identical output. Eight-query execution
remains selected. Synthetic prefill was 578.07 versus 569.78 tok/s and decode was
237.61 versus 230.48 tok/s; these are tiny Q8_0 fixture rates, not IQ3_S checkpoint
rates. The validated 16-query implementation remains an explicit diagnostic
setting and is not enabled by default.

At 4K, the repeated-request test demonstrated policy reuse:

| Request | Decode, tok/s | Proposed / accepted | Reused decision |
| --- | ---: | ---: | --- |
| Plain control | 6.853 | 0 / 0 | No |
| First DSpark | 5.903 | 42 / 18 | No |
| Next DSpark | 6.308 | 28 / 13 | Yes |
| First hashed | 5.326 | 64 / 7 | No |
| Next hashed | 6.875 | 0 / 0 | Yes |
| Hashed after pause expiry | 5.269 | 64 / 7 | No |
| Hashed paused again | 6.858 | 0 / 0 | Yes |

All generated 64 tokens with the same output digest. This shows bounded pause
reuse and re-probing; it does not establish a repeatability estimate or a
universal advantage over explicit plain decoding. Inference defaults retain
compressed weights and Q4T, with the existing target verifier and sampling
contracts. No full release qualification or new independent full-checkpoint
conformance run is claimed.

[Structured evidence](inkling2-four-next-evidence.json) and the
[recovery bundle](../artifacts/inkling2/four-next/README.md) retain exact commands,
source/executable/profile hashes, raw logs, compiler warnings and qualification.
Use this bundle's current profile directory when rebuilding the changed decoder;
the preceding committed profile archive belongs to its recorded source.
