# Inkling's unasked processor profile: int8, file's own rows

From 2026-11-30, `run` and `/work` on the processor take `--arith int8` and
`--repack none` for `inkling2_loop` unless told otherwise. The device keeps
the binary32 profile, the one verified there; a named `--arith` or
`--repack` is kept.

Why:

- The binary32 default decoded at 0.7 tokens a second on the 7840U
  (IQ3_S, Q4T); int8 with no repack decodes at 7.8, row panels at 6.0.
  At 0.7 the graded `/work` tasks cannot finish in their 900 s.
- All nine graded `/work` attempts of 2026-11-27 ran int8 and passed
  ([comparison](inkling2-work-comparison.md)), and the row-major CPU integer
  profile matches both independent checkpoint captures exactly
  ([support matrix](support-matrix.md)). Binary32 has no graded attempt.

Check after the change: the comparison's three drafting-off cases rerun with
the same options minus `--arith int8 --repack none`, same hidden grader.
Evidence: `artifacts/inkling2/int8-default/`.

| Task | Grade | Elapsed s (before, explicit int8) | Decode tok/s | Prompt/reply hashes equal |
|---|---|---:|---:|---:|
| short-edit | PASSED | 500.0 (525.0) | 6.99 | 9 / 9 |
| tool-heavy | PASSED | 700.1 (745.1) | 7.08 | 13 / 13 |
| resumed-edit | PASSED | 685.1 (715.1) | 7.00 | 11 / 11 |

The settings frames record `arithmetic int8`, `repack none`. Every prompt and
reply hash matches the earlier explicit-int8 attempt, so the defaults run the
qualified configuration exactly; the shorter times come from the newer
build. One attempt a case.
