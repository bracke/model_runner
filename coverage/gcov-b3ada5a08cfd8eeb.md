# Linux coverage on 2026-12-21

The combined run covered 140,618 of 156,202 production lines across 268 units
(90.0232%). Source fingerprint b3ada5a08cfd8eeb and toolchain fingerprint
7a5b142391f2b96c match gcov-summary.txt. Its SHA-256 digest is
520b15997bafc42f56df8f18ee8c370576ffe60d78b566b66fc8413b8efb9c1f.

The private phase12-run build used -O1 for production, -O3 for reference
floating-point kernels and -O0 for tests. Instrumentation used -fprofile-arcs,
-ftest-coverage and atomic profile updates. The result applies to this build.

After gcov-tool merge crashed, two independent readings of the same counters
with gcov JSON gave identical totals for the union of covered lines across
89 passing groups. The groups included partitioned tests, snapshots, fuzzing,
confinement, terminal, model and GPU checks. Two optional int8 conformance
partitions failed numerical comparisons (15 in 5/64 and 473 in 9/64).
Their counters were excluded. Both corresponding f32 partitions passed.
