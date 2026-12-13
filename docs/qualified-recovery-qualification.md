# Native qualified recovery qualification

TASK-12A-15 adds the native producer of separately authorized recovery after failed
post-integration verification. The coordinator consumer, A16 real-model safety,
native programme completion and production activation remain separate gates.
The wire and persistence behavior is documented in
[qualified-recovery.md](qualified-recovery.md).

The native recovery owner checks below pass. Coordinator completion, A16 safety
and production qualification remain separate requirements.

The implementation starts from Model Runner
`116b7d2352f50824ab1ce8c41ebf33bc41e1956d`. The compiled candidate snapshot source fingerprint is
`3203e7c638f5f7ce`; the 4,191-file candidate archive SHA-256 is
`60490ee6e45b502b20ce810c670c619f14beba72435475e0349918908a46e19e`.
The candidate archive contains authored tests and performance receipts as well as
the production sources. A subsequent documentation receipt is separate metadata.

| Owner check | Observed result |
| --- | --- |
| Current strict normal and instrumented owner/test builds | Pass; optional private dependency generator limitation retained below |
| Current focused native qualification tests | Normal and instrumented 3/3, zero failed assertions or unexpected errors |
| Final canonical full AUnit stage | 1,228/1,228, zero failed assertions or unexpected errors |
| Final canonical repository stage | 35,767 checks, zero failures |
| Full canonical release parent | Pass, exit zero; strict builds, complete numerical sweep, fixture sensitivity, short/long fuzz and checklist self-test |
| Complete production coverage | Pass, 149,896/166,549 lines (90.001%); 648 selected sources, 266 required production objects, 401 compiled notes |
| Final full canonical numerical comparison | 227,688 sequences, 6,056,520 logits, 7,795 actual device comparisons, zero failures, refusals or unlearned cases |
| Instrumented binary32 numerical comparison | 8,688 sequences, 111,192 logits, zero failures, refusals or unlearned cases |
| Instrumented supplemental partition 2/64 | 8,551 sequences, 109,544 logits, 736 device comparisons, zero failures, refusals or unlearned cases |
| Full instrumented fixture sensitivity | 79,875 tensors, zero unread or unwanted cases |
| Long instrumented fuzz campaigns | Two seeds, each 2,000 containers and 8,000 texts; no escaped, invalid, slow or internal failures |
| New production source audit | All 36 new files; maximum complexity 15, zero budget, size, line-length or broad-handler findings |
| Parent-unit source audits | Existing CLI and workspace findings retained without new violations |
| Applicable formal proof | No new SPARK units; no formal proof claim |
| Public GNATdoc inventory | Exit zero; 239 nonempty public pages, zero missing public pages or authored owner warnings |
| Fresh normal CPU performance | All 28 samples pass fixed-work checks, paired ratios and median floors |


The normal and coverage builds use the isolated committed JPEG dependency
`d26305dd46430b3973f36af00a526ffcf8c0b758`, preserving the user's concurrent SDK
work. Coverage additionally uses byte-exact snapshots of eighteen dependency
source trees. Their original Git heads, source SHA-256 manifests and nineteen
complete dependency source archives are retained in
`qualification-v5/dependency-sources/`. No substitute dependency commit was invented.

The isolated coverage build retains the dependency i18n hook's unsuccessful
attempt to build optional CLDR generator tools without their separate development
dependencies. The hook explicitly keeps existing runtime data, and the actual
selected owner/test strict build passes. No successful generator build is claimed.
GNATdoc retains eleven generated configuration warnings and seven known frontend
diagnostics on private protected/task declarations; it is not a clean private-doc
claim. Dependency diagnostics remain in the raw log.

The fresh performance campaign executes two batches of seven before/after pairs
against the qualified frozen baseline, with alternating order and the second batch
reversed. Every measured process performs its own warmup and the exact fixed work.
Median candidate prefill/decode rates are 146.495/29.988 and 144.617/30.309 tokens
per second. Paired prompt/decode ratio medians are 0.227475/0.420357 and
0.229194/0.419743. Each batch passes the frozen thresholds. Full evidence is in
[phase12-a15-no-adapter-evidence.json](phase12-a15-no-adapter-evidence.json).
The canonical build changed two generated metadata timestamps only; the measured
executable, compiled objects, libraries and compiler arguments remain byte-identical.
An earlier complete setup attempt failed because the retained baseline copy lacked
execute permission. All its records remain separate; the corrected complete fresh
campaign uses no selective retries or exclusions.

Native tests cover exact integration/recovery domains, strict claims and replies,
separate live grants and fences, retained original bytes/absences/permissions,
physical publication faults and interruption, read-only refusals, lifecycle/reopen
policy, prepared failure before restoration, concurrent developer edits,
replacement/deletion and lost ownership, compensation, immutable positive and
negative outcomes, process response loss and read-only terminal replay. A supported
relative store-root test exposed and fixed preimage journal path normalization.
Tests use public native APIs; physical fault fixtures and authority probes are
explicitly simulated. No private native records were fabricated.

An actual default-model coding trial passed its independent edit and run-checks
grade. Actual default and explicit F32 inference/session save/load runs passed
normal/profiled raw-byte and token parity, with complete model and executable
hash checks. These are legacy trial and inference regression evidence; they do not
satisfy A16 or count as production projects or successful remediations.

A separate supplemental int8 partition (`conformance --arith int8 --part 8/64`)
reports 30 numerical disagreements with FOURTH KV cache, first observed in Phi3
and LFM3 Q8_0 fixtures. Current normal, instrumented and the byte-verified frozen
qualified A13 normal executable produce identical non-timing report fields and
first-disagreement text. Numerical and reference sources are unchanged from the
A15 base. Finding `P12-A16-NUM-001` remains open for A16/final numerical
qualification; these arithmetic/cache combinations are not claimed qualified.
All three logs and the instrumented raw counters are retained separately in
`qualification-v4/rejected-int8-partition/`. None of that data contributes to
accepted coverage. The complete default-arithmetic canonical release passes
independently. No tolerance or acceptance threshold was changed.

Evidence is retained in the owning repository's ignored
`artifacts/inkling2/obj/phase12-a15-20261212/` directory. Failed or exploratory runs
remain separate from accepted counters. Coverage uses the unchanged complete Linux
production inventory, with matching compiler-note identities and no source exclusions
or threshold changes. A larger audit-process stack permits reading complete gcov
JSON and changes no production code or gate.

A complete additional instrumented numerical campaign reached its fixed
7,200-second outer safety limit with 31 of 32 partition reports. Its entire raw
counter set, notes, reports and exit status 124 are retained separately in
`qualification-v4/rejected-full-numerical-timeout/`. None of that partial
campaign contributes to accepted coverage or a numerical pass claim.

No database format migration, repository push, notification or production
activation is included. Historical integrations without retained preimages require
intervention. Recovery retains failed remediation verification and creates no
passing verification or successful remediation count.
