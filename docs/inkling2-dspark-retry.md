# Native DSpark retry intervals

The short-edit `/work` run measured **6.23 tok/s decode**, versus **5.49 tok/s**
in the saved control, with identical prompts and replies and a passing independent
grade. Proposals fell from 942 to 337. This is one candidate run against a saved
control; drafting remains opt-in.

The selected change keeps the native Inkling verifier, IQ3_S weights, Q4T target
cache and fixed three loops. After timing establishes that plain decoding is
faster, DSpark waits 256 tokens instead of 64 before probing again. A restored
partial pause does not shrink the next interval below its native minimum.
Existing doubling and the 1,024-token cap remain. Other architectures retain
their policy; optional hashed Inkling drafting already used this minimum.

The source-specific decision persists through retained agent turns and expires
normally. Fresh prefixes discard stale decisions. Sampling, permissions, session
ownership, target verification and numerical tolerances are unchanged. The
tradeoff is delaying a newly profitable drafting opportunity until the next probe.
There are no new allocations or model-weight copies.

One candidate short-edit `/work` attempt used exactly the prior task/settings,
including eight workers, batch 128, 8K context and greedy low-effort generation.
It passed independent grading. All 9 prompt/reply SHA-256 pairs match
the saved control; 1601 generated tokens and 6 tool calls match.

| Measurement | Saved control | Retry candidate |
|---|---:|---:|
| Prefill tok/s | 15.67 | 16.28 |
| Decode tok/s | 5.49 | 6.23 |
| Elapsed seconds, including setup and grade | 575.0 | 530.0 |
| Proposals / accepted | 942 / 429 | 337 / 174 |
| Prompt tokens read / reused | 4138 / 29198 | 4138 / 29198 |
| Peak process RSS, GiB | 10.83 | 10.83 |

The observed decode change is 13.6%; elapsed time fell 7.8%.
This is one candidate measurement against a saved same-protocol control, not a
fresh paired estimate. Prefill also varies despite unchanged prefill code, so
its difference is not claimed as an optimization. The earlier drafting-off
control remains 6.59 tok/s decode. Drafting remains opt-in.

The final release build passed 96 focused AUnit cases. Added native assertions
cover long-pause consumption, exact greedy output, paired positions, expiry,
renewed proposals and fresh-prefix invalidation. Existing fixtures, CPU/Vulkan
operators, agent dispatch, sampling and tool permissions remain covered. Only
generation policy and its tests differ from v33; decoder, quantization and shader
source inputs are unchanged. No full release qualification is claimed.

A preceding batching experiment passed the same 96 cases, including exact
auxiliary logits and cancellation recovery, but measured only 5.57 tok/s against
the 5.49 tok/s saved control while prefill also varied. That added state-management
complexity was not selected. Its patch, hashes, checks and measured attempt are
retained alongside this result; all earlier v33 work remains intact.

[Structured evidence](inkling2-dspark-retry-evidence.json) and
[reproducible commands, patches and logs](../artifacts/inkling2/dspark-retry/)
retain both candidates. Checkpoints and compiled executables remain outside the
portable artifact bundle.
