# IQ4_XS integer rows for Inkling: not adopted

2026-11-30, 7840U CPU, Inkling-2-Mini GSQ-RCO IQ3_S, Q4T, int8, no repack,
drafting off. Evidence and the patch: `artifacts/inkling2/iq4xs-rows-null/`.

Inkling's IQ4_XS attention gates have no integer kernel on plain rows and
take the floating-point path (about 6 GB/s, 6.6 ms of a ~120 ms token). The
patch decodes IQ4_XS through the grid formats' block decode (nibbles through
one table shuffle per sub-block, six-bit scale less 32) and the existing byte
products against Q8_K activations: llama.cpp's IQ4_XS arithmetic. A test
checks it against the decoded weights for 1-10 vectors.

Speed, three alternated pairs on a 1,145-token prompt: decode 7.59 to
7.99 tok/s (+5%), prompt 29.3 to 29.9.

Graded `/work` tasks (independent grader, 900 s each, one attempt each):

| Task | Floating-point gate | Integer gate |
|---|---|---|
| short-edit | PASSED | PASSED (275 s) |
| tool-heavy | PASSED | PASSED (460 s) |
| resumed-edit | PASSED | FAILED |
| find | PASSED | PASSED |
| styled | PASSED | PASSED |
| convention | PASSED | FAILED |
| times-negative | PASSED | PASSED |
| subtract | PASSED | PASSED |
| described | PASSED | PASSED |

9/9 against 7/9. Both failures are the same: replies thinking at length to
the 256-token limit again and again until the task is blocked. Greedy
trajectories change with any arithmetic change, so two failures do not prove
the integer gate worse, but task success outranks speed and the
floating-point gate is the qualified one. Not adopted; the gates stay on the
floating-point path.
