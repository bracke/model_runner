# Native Inkling `/work` comparison

All nine attempts passed independent grading, with identical prompt and reply
hashes across modes for every scenario. Drafting off had the highest decode rate
in each scenario. Lookup stayed close to the control; DSpark was slower and used
more memory. Keep drafting opt-in for these workloads. These single attempts do
not establish a general ranking across coding tasks.

One actual Ada task attempt per mode and scenario, using the same frozen native
build. Modes are drafting off, four-token ordinary context lookup, and seven-token
DSpark. The checkpoint is GSQ-RCO IQ3_S, with Q4T target KV, int8 arithmetic,
eight CPU workers, batch 128, 8K context, greedy sampling and low reasoning effort.
Fixed model loop count remains three. No external model executor was used.

The tasks are the existing `agent-trial edit` and `delegate-edit` fixtures. The
resumed edit is interrupted at its first tool announcement, reaccepted, then
continued in the same interactive process. Its two invocations have the same
900-second limit in every mode. Success requires the independent hidden grader;
model completion text alone is insufficient.

| Task | Drafting | Grade | Prefill tok/s | Decode tok/s | Elapsed s | Read / reused tokens | Peak RSS GiB |
|---|---|---|---:|---:|---:|---:|---:|
| short-edit | off | PASSED | 16.02 | 6.59 | 525.0 | 4138 / 29198 | 10.19 |
| short-edit | dspark | PASSED | 15.67 | 5.49 | 575.0 | 4138 / 29198 | 10.83 |
| short-edit | lookup | PASSED | 15.60 | 6.46 | 535.0 | 4138 / 29198 | 10.20 |
| tool-heavy | dspark | PASSED | 15.65 | 5.91 | 785.1 | 7069 / 31206 | 11.25 |
| tool-heavy | lookup | PASSED | 15.85 | 6.56 | 750.1 | 7069 / 31206 | 10.48 |
| tool-heavy | off | PASSED | 15.76 | 6.77 | 745.1 | 7070 / 31205 | 10.47 |
| resumed-edit | lookup | PASSED | 15.84 | 6.40 | 740.1 | 7275 / 29198 | 10.21 |
| resumed-edit | off | PASSED | 16.44 | 6.62 | 715.1 | 7275 / 29198 | 10.20 |
| resumed-edit | dspark | PASSED | 15.76 | 5.52 | 785.1 | 7275 / 29198 | 10.90 |

Prefill and decode rates sum completed native generation timers across root and
helpers. Cancelled requests are retained separately: their requested token counts
do not prove how many prompt tokens were actually evaluated. They remain included
in elapsed time, and raw counters are preserved in the evidence.
Elapsed time includes startup, loading, setup, work and grading. Native work
figures, prompt/reply SHA-256s, proposals, acceptance and per-role metrics are in
the linked evidence. Root work figures already include helper wall time and must
not be added to helper wall time again. For resumed cases the stdout task timing
describes the final invocation; elapsed time includes both invocations.
Peak RSS is the largest process RSS;
sampled scope memory can undercount shared mapped weights.

This is one attempt per cell, without a confidence interval or task warmup.
All scenarios use the same saturating-Add requirement, so this is a workflow
comparison rather than the planned 30-task adoption benchmark or a Qwen comparison.
The saved raw CPU control remains
26.65 tok/s prefill / 16.59 tok/s decode under its different 2048/512 protocol.
These actual coding prompts do not reproduce that decode rate.

Generation instrumentation is opt-in under `MODEL_RUNNER_REPORT_SETTINGS=1`;
it hashes existing prompt/reply strings and records existing timers without token
capture or changes to inference mathematics. The trial harness now forwards its
existing output-directory option, supports interruption/resumption, writes a live
log outside the actor tree, and refuses an unconfined actor beneath an initialized
parent project. The same frozen binary passed 96 focused AUnit checks and grader
controls before measurement. No build or other model workload ran alongside a
timed attempt.

An initial rejected setup inherited the repository's project and changed its
configuration. That state was restored before any measured attempt; no task or
requirement was changed. All measured actors ran under `/tmp`, with a new parent
project guard. The restoration hashes still match after the comparison. Private
parent-state backups remain excluded from the portable artifacts.

See [machine-readable evidence](inkling2-work-comparison-evidence.json),
[protocol and retained logs](../artifacts/inkling2/work-comparison/), and the
[implementation](inkling2-dspark-work.md).
