# /work sessions reuse kept prompts

Measured 2026-11-30 on the 7840U, CPU only: Inkling-2-Mini GSQ-RCO IQ3_S,
Q4T keys / Q4 values, int8, no repack, eight workers, batch 128, context
8,192, drafting off; the three graded `/work` cases of
[the int8 default](inkling2-int8-default.md), same options without
`--no-cache`, same hidden grader, run in order short-edit, tool-heavy,
resumed-edit from an empty cache. Evidence: `artifacts/inkling2/prompt-cache/`.

## Before

Every `/work` session opened empty -- the root's, each helper's, a resumed
run's -- and read its system text and tools again. The prefill cache that
`run` keeps was off for agents. At about 17 prompt tokens a second each
cold start of 3,100 tokens cost about 180 s, 25-45% of a case.

## Change

1. A `/work` session that starts empty adopts the kept file whose prompt
   begins most as its own does (`Kept_Prompts`, the same files and key as
   `run`), and keeps its first turn for the next. `--no-cache`,
   `--load-session`/`--save-session` and scripted replies leave it off.
2. Snapshots carry Inkling's turn checkpoints. Without them the first step
   back from an adopted session -- the last prompt token read again for its
   logits -- rebuilt the whole prefix: 3,136 "reused" tokens were replayed
   in about 140 s, hidden from the prompt time.
3. Four-bit caches are saved as their rows' bytes and scales. They were
   written as binary32 and re-encoded through the transform on reading,
   which did not give the same codes: a run that found its prompt kept
   answered differently from one that read it (seen once the replay in 2
   stopped hiding it). Files are about a fifth the size (1,679 tokens:
   692 MB to 127 MB). This applies to `run`'s cache for every model with
   a four-bit cache.
4. `run` asks for prefix reuse when it writes the cache, so its files carry
   checkpoints too.
5. A rewind's replay counts as prompt time: a cached run reported 0.1 s and
   took 45.
6. The cache trim counted only the first 4,096 files of the folder; the
   cache had 9,421 and was 12 GB against its 8.

## Results

| Case | Grade | Elapsed s, before / after | Prompt tokens read | Prompt s | Hashes equal |
|---|---|---:|---:|---:|---:|
| short-edit | PASSED | 500 / 505 | 4,138 / 4,138 | 253 / 253 | 9 / 9 |
| tool-heavy | PASSED | 700 / 640 | 7,070 / 3,725 | 416 / 236 | 13 / 13 |
| resumed-edit | PASSED | 685 / 325 | 7,405 / 1,133 | 425 / 64 | 11 / 11 |

Every prompt and reply hash equals the attempt without the cache.

- short-edit starts from an empty cache: nothing to reuse, and it writes the
  file the other two read.
- resumed-edit: both cold starts adopt short-edit's file (3,136 of 3,137
  tokens, 0.1 s each).
- tool-heavy: its helper adopts 3,247 of 3,405 (10.5 s). Its root shares
  only the first 1,927 tokens (system text and tools) with short-edit's
  file, whose checkpoints lie near its end, so those 1,927 were replayed
  (about 145 s, the gap between elapsed and model time). That session
  keeps a checkpoint at the divergence; the next task with the same start
  reuses it. With `run`: two prompts sharing 1,200 tokens of a kept one,
  the first took 45 s, the second 3.4 s.

`run`, 1,679-token prompt, 24 tokens out: 94 s uncached, 5-7 s cached,
identical text (before change 3 the cached text differed from the eighth
token).

## Open

- The first task with a new start after a fresh build replays the shared
  part once (above). Snapshots are keyed by build, so every rebuild starts
  the cache empty.
- One attempt a case; the first attempt round (build before changes 3-6)
  had the same grades and hashes, with the hidden replays.
