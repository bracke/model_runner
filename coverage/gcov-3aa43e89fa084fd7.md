# Linux coverage on 2026-12-19

The combined run covered 140,716 of 156,336 production lines across 268 units.
SHA-256 of gcov-summary.txt is d0bab7980eccaaf04e60914a7e77e7d266066c5200446b73dddf63890b3e554e.

The private phase12-run build used -O1 for production, -O3 for reference
floating-point kernels and -O0 for tests. Instrumentation used -fprofile-arcs,
-ftest-coverage and atomic profile updates. Optimization changes which lines
gcov counts. The previous -O0 result used 180,066 lines and is preserved in
prior-7cd98e7cfef49202.txt. This run does not establish 90% at -O0.

Counters include passing test partitions, snapshot, fuzz, CPU and GPU
conformance, model, confinement and interactive checks. Changed test cases
were rerun against the same production build. Repeated measurement of the
merged counters gave the same summary. No deployment was performed.
