# Complete attention score tiles

The native CPU 4K/64 comparison measured **23.39 → 23.11 tok/s prefill**
and **6.57 → 6.19 tok/s decode**.
Both builds read 4,096 new prompt tokens, generated 64 tokens and produced the
same output digest. Selection: **not retained**.

| Measurement | Control | Candidate |
|---|---:|---:|
| Prefill tok/s | 23.392 | 23.114 |
| Decode tok/s | 6.567 | 6.192 |
| Attention, prefill plus decode seconds | 49.783 | 51.741 |
| Major page faults | 588 | 546 |
| First emitted text, seconds | 175.256 | 177.368 |
| Peak process RSS, GiB | 10.129 | 10.120 |

The observed prefill change is -1.19%. This is one warmed fresh session per
build, candidate then control, not an estimate of repeatability. Both use the same
pinned code prompt, IQ3_S checkpoint, Q4T cache, three loops, eight CPU workers,
batch 128, context 4,352, int8 arithmetic, no repacking and drafting off. The
existing full-turn benchmark skips automatic warmup and diagnostic reruns. No
build, test or other model workload was launched concurrently with a measurement.

An initial control preflight was refused by the existing host-load guard before
model loading. It is retained as a rejected setup, not a measured inference run.
An initial full control then incurred 38,228 major page faults reading weights;
that cold-cache run is retained under diagnostics and excluded from the paired
speed claim. The already-warmed candidate was followed by one warmed control.
All measured arms use `--wait 5` and honor that same guard.
Each process has a 22 GiB scope with swap disabled. Scope memory can undercount
shared mapped weights; the table reports peak process RSS.

The candidate changed the existing adapter's grouped attention loop. A complete
eight-position tile proves its causal and sliding-window bounds once per query.
It retains the original learned bias, sink, scaling and chronological maximum
fold, then copies the contiguous score row. Boundary tiles retain the checked
per-position path. Non-fused attention still stores raw scores before its normal
finish. No allocation, cache format, physical/logical layer mapping, backend
ownership or quantization changes are introduced.

The unchanged control first passed expanded scalar and partition comparisons.
The candidate passed all 96 focused native CPU/Vulkan, generation, sampling
and agent cases. Added checks compare scalar execution with partitions of 2, 3,
4, 7, 8, 9, 15, 16, 17, 31 and 32 tokens, using exact logits under exact and Q4T
caches. Existing independent fixture files and tolerances are unchanged. The
v35 relative-load kernel and earlier DSpark retry optimization remain intact.
The production executable was restored byte-for-byte to v35. The additional
passing exact-partition tests remain, and the restored build passed the same
96 focused cases. The candidate's slower result is not retained in inference.
No new full release or full-checkpoint independent conformance result is claimed.

[Structured evidence](inkling2-score-tiles-evidence.json) and
[prompt, commands, source patch, hashes and logs](../artifacts/inkling2/score-tiles/)
retain the experiment. Executables and model weights remain outside the portable
artifact bundle.
