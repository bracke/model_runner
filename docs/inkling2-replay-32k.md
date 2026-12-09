# Long-context replay at 16K and 32K

Measured 2026-11-30 on the 7840U, CPU only: Inkling-2-Mini GSQ-RCO IQ3_S, Q4T
cache, int8 arithmetic, no repack, eight workers, batch 128, plain decoding
(`--draft-tokens 0`), one generated token a turn, through
`tests speed --full-turns` (one retained target session, each file a complete
prompt). Nothing else ran beside it. Evidence: `artifacts/inkling2/replay-32k/`.

The corpus nests the existing `edit-16384` / `edit-32768` repository prompts
(b1688ea9 render). Each depth gets the base prompt, the base with a 419-token
`read_file` tool result appended (tool turn), a single-character edit inside
that tool result about 380 tokens from the end (deep edit, before both tail
checkpoints), and a second edit one line further on (nearby edit).

## Before: 1a6faa28

| Case | Prompt | New | Replayed | New-token prefill | First text |
| --- | ---: | ---: | ---: | ---: | ---: |
| base 16K | 16,383 | 16,383 | 0 | 794.9 s | 795.1 s |
| tool 16K | 16,802 | 419 | 0 | 25.2 s | 25.4 s |
| deep edit 16K | 16,804 | 381 | 136 | 23.2 s | 31.5 s |
| nearby edit 16K | 16,805 | 360 | 158 | 21.9 s | 31.5 s |
| base 32K | 32,768 | 16,432 | 49 | 1,106.3 s | 1,109.8 s |
| tool 32K | 33,187 | 419 | 0 | 32.8 s | 33.0 s |
| **deep edit 32K** | 33,189 | 381 | **32,808** | 29.9 s | **1,845.6 s** |
| nearby edit 32K | 33,190 | 360 | 22 | 28.3 s | 30.4 s |

The base 32K turn no longer pays the earlier run's 756 s rebuild
(`coding-long-evidence.json`: 1,850 s to first text, now 1,110 s): it restores
the 16K prompt's checkpoint and replays 49 tokens.

The 32K deep edit rebuilt the whole prefix. The checkpoint was held, but
`Inkling_Replay` restores one only while every sliding layer still holds the
window before it (`Origin + Window <= Base`). A slide keeps the window
(1,024) plus 64 positions, so just after one a checkpoint is reachable about
64 tokens back. The 16K edits happened to fall where the ring had room; the
32K one fell just after a slide.

## Fix

`Checkpoint_Reach`: Inkling's windowed layers keep 2,048 positions more,
in their cells and in what a slide keeps. Attention still reads the window
only. The cost is 20 layers of 2,048 cells: 47 MB at Q4T, 168 MB at f16.
Other architectures are unchanged. Regression: "a turn checkpoint stays
restorable after the window slides past it" (reports `REWIND_UNAVAILABLE`,
nothing reused, without the fix).

## After, the 32K turns from a fresh session

| Case | Prompt | New | Replayed | New-token prefill | First text |
| --- | ---: | ---: | ---: | ---: | ---: |
| base 32K (fresh) | 32,768 | 32,768 | 0 | 1,899.5 s | 1,899.8 s |
| tool 32K | 33,187 | 419 | 0 | 32.8 s | 33.0 s |
| **deep edit 32K** | 33,189 | 381 | **136** | 30.0 s | **40.9 s** |
| nearby edit 32K | 33,190 | 360 | 158 | 28.4 s | 41.0 s |

Deep edit 1,845.6 s to 40.9 s. Peak RSS 11.2 GB (11.9 GB before). Output
digests match throughout.

## Nearby edits: the boundary kept after any replay

The nearby edits replayed from the same older checkpoint (136–158 tokens,
8–12 s at this depth): the boundary at an edit was kept only after a full
reconstruction. Since 2026-12-09 it is kept after any replay to an edit,
deep or near the tail, in the fallback slot; the fallback it replaces moves
to slot four where that is the later, so an edit between the two still
finds it. Measured 2026-12-09 the same way, from a fresh session:

| Case | Prompt | New | Replayed | New-token prefill | First text |
| --- | ---: | ---: | ---: | ---: | ---: |
| base 32K (fresh) | 32,768 | 32,768 | 0 | 1,488.6 s | 1,488.8 s |
| tool 32K | 33,187 | 419 | 0 | 25.8 s | 26.0 s |
| deep edit 32K | 33,189 | 381 | 72 | 27.8 s | 28.0 s |
| **nearby edit 32K** | 33,190 | 360 | **22** | 23.7 s | **23.9 s** |

Nearby edit 41.0 s to 23.9 s, deep edit 40.9 s to 28.0 s. Prefill itself is
faster than on 2026-11-30 (kernel work since: base 1,899.5 s to 1,488.6 s),
so the replay counts are the cleaner comparison: 158 to 22 and 136 to 72.
Output digests match throughout. Single run.
