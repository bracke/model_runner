# Phase 12 safety integration progress

TASK-12A-16 remains in progress. This record does not qualify a production deployment or real-model remediation.
The separately authorized native recovery producer remains qualified at
`7426951bb415483a68e9d097dd1ae78a69832ec1`.

## Conformance process failures

A direct `tests conformance --part K/N` invocation previously printed a report and returned success even when
that report contained numerical failures. Its parent retained only whether the subprocess started and ignored
exit status and timeout. A child could print a complete clean-looking report, exit unsuccessfully, and leave the
aggregate clean.

The correction preserves the report while returning failure for an unsuccessful numerical partition. The parent
retains the complete process outcome and counts an unsuccessful subprocess as refused, including one that
printed a clean-looking report. Numerical tolerances, matrix membership and all production inference arithmetic
remain unchanged.

An Ada subprocess fixture prints the same complete clean-looking report in both cases. Its normal mode succeeds;
its explicitly selected negative mode exits unsuccessfully. The parent regression fails against the old gate and
passes with the correction. The integrated AUnit case checks both directions. The complete test validation build
passes, and the full suite with loopback access and reference-device checks passes 1,229/1,229 tests with no failed
assertions or unexpected errors. A genuine default-arithmetic partition 8/64 exits 0 with zero numerical failures;
the corresponding integer-activation partition reports the same 30 pre-existing failures and now exits 1. Both
include 256 device sequences. This verifies failure reporting without closing the numerical finding.

All 724 tracked production, compiler-policy and root dependency-declaration inputs are byte-identical to the
qualified A15 producer. The test/harness corrections do not change an inference algorithm or public native work
capability; the newly built and qualified executables emit byte-identical work capabilities. Complete A16 and final
release qualification remain pending.

## Socket fixture cleanup

An initial full-suite run used network isolation. Socket creation failed with `Operation not permitted` before
the HTTP fixture could start its server task; task finalization then waited indefinitely for that unstarted task.
The run was stopped and rejected. The fixture now offers a termination alternative before its start rendezvous,
so setup failure is reported rather than hanging the suite. This does not turn denied socket setup into success.

The targeted denied-socket run now exits unsuccessfully in well under a second, with the original socket error.
The same test passes with loopback access. The repeated complete suite with that required access and
reference-device checks passes 1,229/1,229. These setup and cleanup observations do not establish numerical success.

## Open numerical finding

`P12-A16-NUM-001` remains open: the existing integer-activation/four-bit-cache partition 8/64 reports 30 numerical
failures on the qualified recovery producer and on frozen A13 binaries. A reduced CPU-only diagnostic reproduces
all 30, with worst absolute disagreement `0.743631456786439`.

A single Phi3 Q8_0 plain eight-token trace shows element 15 of the first value cache row changing from reference
`0.2414055794492643` to integer production `0.247397631`. Four-bit rounding selects codes 8 and 9 respectively.
The difference grows through subsequent layers. This establishes a quantization-boundary crossing, not a
proven cache indexing or packing error. No tolerance waiver, matrix exclusion or floating-point fallback was used.
The failure remains a failure after the process-status correction.

## Coordinator failure escalation

Quality Manager `2968dd5851a3d89102fb30c63db63adda1e1599a` retains a failed native application's exact operation
and source, atomically stops work in `Needs_Intervention`, and preserves a negative result on historical replay.
Its normal and atomic instrumented suites pass 34/34 groups, complete coverage is 13,291/14,690 lines, and the
actual SDK/native CLI/authority failure injection passes restart and developer-edit preservation. Original agent
and upstream qualification witnesses in that bridge are explicitly simulated. The owning receipt is
[Safety integration progress](../../quality_manager/docs/phase12/safety-integration-progress.md).

Full cross-owner real-model safety, native programme receipts and the later production project/remediation counts
and scheduled-day window remain separate requirements.
