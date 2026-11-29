# IQ3_S expert down-path integration

The native CPU comparison measured **23.44 → 24.22 tok/s prefill**
and **6.34 → 7.04 tok/s decode**.
Selection: **retained**. Both builds processed 4,096 new prompt tokens,
generated 64 tokens and produced the same output digest.

| Measurement | Control | Candidate |
|---|---:|---:|
| Prefill tok/s | 23.438 | 24.222 |
| Decode tok/s | 6.341 | 7.037 |
| Feed-forward, prefill plus decode seconds | 72.627 | 69.976 |
| Major page faults | 737 | 0 |
| First text, seconds | 174.933 | 169.264 |
| Peak process RSS, GiB | 10.136 | 10.145 |

The change admits IQ3_S experts to the existing combined down path. Exact
reference SiTU is computed on one 256-value block while preparing its Q8_K
activation input. The native down product writes supported groups directly to
routed output rows. Groups beyond the mapped-product limit keep the existing
buffered fallback. Bias handling, reference rounding, physical weight ownership,
expert order and the output reduction are unchanged. The model weights remain
compressed IQ3_S and retained KV uses Q4T; no checkpoint conversion or weight
expansion is involved.

The control first passed the expanded exact product check. That check compares
whole-row SiTU plus separate packing against blockwise transformation and routed
down output for groups of 1, 3, 8, 16 and 32. It uses nine-block expert rows,
nonzero bounds, sparse destinations and sentinel rows. A 32-member mapped call
is refused without output changes, then its buffered fallback matches. Existing
independent IQ3_S fixtures are still checked. The candidate passed all 96 focused
CPU/Vulkan, generation and agent cases, including scalar-versus-batch logits and
states for IQ3_S experts. An initial test incorrectly expected mapped output for
32 members; its diagnostic is retained, and the test was corrected to check the
existing limit and fallback before enabling the candidate.

The observed prefill change is 3.34%. This is one paired measurement,
control then candidate, with no confidence interval. Both use eight CPU workers,
batch 128, int8 arithmetic, no weight repacking, context 4,352 and drafting off.
Each arm reads the checkpoint sequentially outside timing to warm the OS file
cache, then runs one fresh full-prompt session with no prompt reuse or inference
warmup. No build, test or other model job runs concurrently. Both honor the
existing host-idle guard with `--wait 5` and a 22 GiB scope with swap disabled.
Scope charging can omit already-shared pages; the table reports process RSS.

All prior v35 improvements and protected integer kernels are retained.
The candidate is installed.
No full release or new full-checkpoint independent conformance result is claimed.
DSpark, autonomous tasks, Vulkan throughput and 16K/32K contexts were not timed.

[Structured evidence](inkling2-iq3-fused-down-evidence.json) and
[prompt, commands, patch, hashes and logs](../artifacts/inkling2/iq3-fused-down/)
retain the experiment. Executables and model weights are excluded.
