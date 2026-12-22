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

## Numerical finding and oracle repair

`P12-A16-NUM-001` originally reported that the integer-activation/four-bit-cache partition 8/64 had 30 numerical
failures on the qualified recovery producer and on frozen A13 binaries. A reduced CPU-only diagnostic reproduces
all 30, with worst absolute disagreement `0.743631456786439`.

A single Phi3 Q8_0 plain eight-token trace shows element 15 of the first value cache row changing from reference
`0.2414055794492643` to integer production `0.247397631`. Four-bit rounding selects codes 8 and 9 respectively.
The difference grows through subsequent layers. This establishes a quantization-boundary crossing, not a
proven cache indexing or packing error. No tolerance waiver, matrix exclusion or floating-point fallback was used.
The failure remains a failure after the process-status correction.

The subsequent [int8/cache conformance repair](int8-cache-conformance.md) models activation rounding before
cache rounding independently, rather than comparing int8 caches with floating-input caches. The original complete
partition now exits 0: the same 8,110 sequences, 158,272 compared values and 256 device sequences have zero
failures, refusals or unlearned expectations. Published tolerances and production inference arithmetic are
unchanged. This resolves the reported oracle mismatch without claiming reduced quantization loss or qualifying
the complete int8 cross product.

## Coordinator failure escalation

Quality Manager `2968dd5851a3d89102fb30c63db63adda1e1599a` retains a failed native application's exact operation
and source, atomically stops work in `Needs_Intervention`, and preserves a negative result on historical replay.
Its normal and atomic instrumented suites pass 34/34 groups, complete coverage is 13,291/14,690 lines, and the
actual SDK/native CLI/authority failure injection passes restart and developer-edit preservation. Original agent
and upstream qualification witnesses in that bridge are explicitly simulated. The owning receipt is
[Safety integration progress](../../quality_manager/docs/phase12/safety-integration-progress.md).

Full cross-owner real-model safety, native programme receipts and the later production project/remediation counts
and scheduled-day window remain separate requirements.

## Independent source owner bindings

The genuine candidate exposed two upstream defects: repeated read transactions retained MVCC identities, and
operational native records changed AQ's authored-source identity. Database `182aa7a2` qualifies scoped transaction
identity and read cleanup; AQ `0b284059` qualifies the authored-source boundary and declared native capability
extensions. Their original workspaces retain the exact preexisting user state.

Improve `478d8b14` captures distinct AQ, working-tree, native-source, native-project and native-policy identities
before planning. Quality Manager `c120c429` retains that complete binding and exact findings atomically behind an
immutable content reference, then checks each native identity against its own role. Legacy plans remain readable;
missing native bindings cannot authorize new execution. No cross-owner fingerprint equality is inferred.

Both fixes are qualified and applied locally. Improve passes 139/139 normal and atomic instrumented tests with
complete coverage of 9,126/10,061 lines. Quality Manager passes 35/35 in both profiles, all five native programme
adapter groups, and complete coverage of 13,503/14,916 lines. Applicable strict builds, proof, documentation,
source-audit comparisons and owner release checks pass. The original coordinator's 2,193 native files and existing
working changes remain byte-identical. Qualification artifacts are retained in each owner's ignored
`obj/phase12-source-owner-bindings-a16-20261213/` directory.

The actual default Qwen4 execution remains an isolated, unintegrated candidate. AQ measures candidate run 7, and
the final Improve producer repeats the exact preliminary target conclusion and nine substitution refusals while
leaving authoritative verification history empty. Nine source-bound work records survive coordinator replay and
reopening. Actual authored-source drift and assessment substitution are refused, after which all 163 native and
authored file identities match their original bytes. The native legacy integration route refuses missing
independent authorization with `MR-FRAMEWORK-0029`; all eleven registered authored files remain unchanged.

The ordinary Summary portfolio still reports the registered project as incomplete and excludes candidate runs
from registered history. The reporting check preserves both database files byte for byte. Raw outcomes, SDK
drivers, exact owner commits, source archives and database snapshots are retained in the ignored
`artifacts/inkling2/obj/phase12-a16-20261213/real-candidate/final-source-binding-qualification/` directory.

These observations qualify the owner corrections and the stated partial safety scenarios. They do not establish
the complete seven-gate candidate qualification, genuine qualified integration/recovery, A16 completion or
production eligibility. A fresh isolated fixture is being measured with source bindings established before its
initial publication and model execution. The earlier candidate is preserved rather than assigned a later plan's
identity. The numerical oracle repair above does not close the 75 downstream B-G tasks, production counts or
the actual scheduled operating window, which remain pending.

## TASK-12B-08 snapshot verification, 17 December 2026

The [native snapshot guard](state-snapshot-quiescence.md) participates in
Quality Manager's coordinated snapshot checks. The following 1,301 production
files matched the SHA-256 inventories at the indicated revisions.

| Repository | Revision | Files |
| --- | --- | ---: |
| Ada Quality | `22c5c7e495` | 206 |
| Improve | `cfef2a36a8` | 171 |
| Ada Quality Summary | `4efbd49fd3` | 52 |
| Model Runner | `3d7b4d3584` | 655 |
| Quality Manager | `8fd9187c82` | 217 |

The [five manifest digests](phase12-snapshot-manifests.sha256) pin the
local evidence for this replay. The coordinator receipt also records the
four producer manifest digests. Independently counting unique emitted
lines and comparing per-file totals reproduced Model Runner's
150,547/167,217 covered lines (90.03%).

The archived Model Runner snapshot suite runs separately from the
1,240-case suite. Use the five-case executable from the qualification
archive because the earlier `normal-images.tar.gz` contains only four
cases. The following replay checks the manifests and their contents
before running the native, coordinator and cross-owner snapshot suites
in disposable storage.

```sh
tools/phase12-run sh -ec '
    index="$PHASE12_SOURCE/docs/phase12-snapshot-manifests.sha256"
    (cd "$PHASE12_SOURCE" && sha256sum --quiet -c "$index")
    while read -r digest manifest; do
        (cd "$PHASE12_SOURCE/${manifest%/*}" && sha256sum --quiet -c MANIFEST.sha256)
    done < "$index"
    root="$PHASE12_SOURCE/artifacts/inkling2/obj"
    mr="$root/phase12-b08-mr-state-snapshot-20261217"
    qm="$root/phase12-b08-state-snapshot-20261217/normal-images/tests/bin"
    tar xzf "$mr/qualification-evidence.tar.gz" final-normal/state_snapshot_tests
    timeout 90 final-normal/state_snapshot_tests
    for test in storage_snapshot_tests state_snapshot_contract_tests; do
        cp "$qm/$test" .
        timeout 90 "./$test"
    done
'
```

All five manifests and their contents verified. The archived replay passed
five native cases, four coordinator cases and three cross-owner cases.

The expanded snapshot suite passed six cases in a separate GNAT
15.2.1 build with `-O1`. Two guards observed the same revision while a
third reader ran in a separate process. Releasing one guard and refusing
a wrong identity left the other guard's writer exclusion intact. After
the final guard went out of scope, a writer could open the project.
The invocation fixture also confirmed that committed start and cancellation
events advanced the generation and changed the snapshot identity while
preserving the project identity. These checks do not change the archived
five-case result or its coverage figures.

Quality Manager's release checklist passed. Reprocessing the existing
instrumented counters in a private workspace with the archived coverage
reporter reproduced 17,097/18,665 lines (91.60%). The reconciliation JSON
matched the retained report byte for byte, including the digests of the
two summaries and both line and file inventories. This replay used the
existing test executions. Native task completion, coordinated backup
collection and restoration each require separate evidence.

## TASK-12B-08 native admission fixture, 17 December 2026

The [Quality Manager controller](../../quality_manager/docs/phase12/native-snapshot-receipts.md)
and its standalone AUnit admission test built with GNAT 15.2.1 and
`-O1` inside `tools/phase12-run`. The protected five-owner reference had
SHA-256 `a33dae372368432e9c1288d36cbacaa8450db86240d7bc11da52ba61dcc03f93`.
The catalogue check passed for 94 tasks and 19 requirements.

The admission case passed on disposable programme copies. It refused
generic verification, substituted evidence, an existing audit and a
reopened A16 prerequisite. The positive copy admitted `TASK-027` at
generation zero with all seven gates and the 1,200-second limit intact.
Other task histories were unchanged. A document without captured model
work could not complete the task.

A separate synthetic audit passed the document checker. Changing Improve's
covered count from 9,200 to 9,201 failed the owner row check. A wrong
profile digest and an edit to the copied coordinator snapshot specification
were also refused. No model was run during this fixture. The task was
still a candidate when the temporary executables and fixtures were
discarded.

## TASK-12B-08 live audit, 17 December 2026

The approved controller export matched the executable used for the
second isolated admission test. Its SHA-256 was
`d7f505c248d0e28fea1b2533077fa38a07aba7cc11226883824cc416f0a72721`.
Quality Manager commit `4eb0605691d4fab02c659109471f0728ebbf0534`
contains the controller source. The launcher returned to read-only
operation after export.

Qwen4 completed the bounded document audit in generation 1 with
`INV-000030`, result `RES-03A739BB10BB4206`, and 3,383 output tokens
in 208 recorded seconds. The native task retained `VER-000088` and
the independent recheck passed as `VER-000089`. The only new authored
file was `docs/phase12/native-snapshot-audit.md` in Quality Manager.
Existing authored files and unrelated native task histories matched
their pre-execution checksums.

The captured prose overstates the scope of writer exclusion. Each
guard excludes supported owner writers. Unrelated filesystem writers
can still change files and require separate checks. The captured
document remains unchanged.

The programme has 27 complete tasks and 67 candidates. This result
does not establish backup publication, restoration, real remediation
or production qualification.

## Inventory audits, 17 December 2026

The [Quality Manager checkpoint](../../quality_manager/docs/phase12/implementation-status.md)
records 29 complete tasks and 65 candidates after two live Work runs.
Both ran once at generation 1 and passed independent verification.

| Inventory | Task | Invocation | Native receipt | Independent recheck |
| --- | --- | --- | --- | --- |
| Backup | TASK-028 | INV-000031 | VER-000091 | VER-000092 |
| Dependency | TASK-033 | INV-000032 | VER-000094 | VER-000095 |

The controller at `1af0078` passed isolated admission and refusal tests
before installation. Its installed SHA-256 matched the tested executable.
Existing authored files and unrelated task records retained their digests.
The checkpoint corrects the captured prose on cooperative holds, recovery
points, coverage scope and archive identities. No backup drive writes or
production activation occurred.

## Publication and graph audits, 17 December 2026

Quality Manager now records 31 complete tasks and 63 candidates.
Both Work runs used generation 1 and passed all seven gates.

| Task | Invocation | Native receipt | Independent recheck |
| --- | --- | --- | --- |
| TASK-029, atomic backup publication | INV-000033 | VER-000097 | VER-000098 |
| TASK-034, persistent portfolio graphs | INV-000034 | VER-000100 | VER-000101 |

The [implementation](../../quality_manager/docs/phase12/portfolio-publication.md)
at `3c69c5c` covered 16,772 of 18,102 production lines. Controller
`9d9286a` passed disposable admission checks before installation. The
captured changes were confined to the two audit documents. Publication
was tested in private temporary storage. The dedicated drive was untouched.

## Scheduling and graph queries, 17 December 2026

The [Quality Manager implementation](../../quality_manager/docs/phase12/backup-schedule-and-graph-queries.md)
at `ff53b73` covered 17,240 of 18,601 production lines. Controller
`cf3029c` passed isolated admission and refusal tests before installation.
Both local Work runs completed on generation 1 with all seven gates.

| Task | Invocation | Native receipt | Independent recheck |
| --- | --- | --- | --- |
| TASK-030, backup scheduling and retention | INV-000035 | VER-000103 | VER-000104 |
| TASK-035, bounded graph algorithms | INV-000036 | VER-000106 | VER-000107 |

The programme has 33 complete tasks and 61 candidates. Existing authored
files and unrelated task records retained their digests. Scheduling and
pruning used disposable storage. No live timer or production activation
was enabled.

## Restore staging and dependency evidence, 17 December 2026

The [Quality Manager SDK](../../quality_manager/docs/phase12/restore-and-invalidation.md)
at `d302d83` covered 17,427 of 18,863 production lines. Controller
`6f5fea5` passed isolated admission and refusal tests before installation.
Both local audits completed in generation 1 and passed independent checks.

| Task | Invocation | Native receipt | Independent recheck |
| --- | --- | --- | --- |
| TASK-031, staged restore verification | INV-000037 | VER-000109 | VER-000110 |
| TASK-036, dependency evidence invalidation | INV-000038 | VER-000112 | VER-000113 |

The programme has 35 complete tasks and 59 candidates. Existing authored
files and unrelated task histories retained their digests during the audits.
Restore tests used disposable storage. The dedicated backup drive and live
databases were untouched. Production remains inactive.

## Recovery drill and candidate overlays, 17 December 2026

The [Quality Manager drill and overlay adapter](../../quality_manager/docs/phase12/observation-drill-and-overlays.md)
at `f17f58d` covered 17,504 of 18,940 production lines. Controller
`a34f468` passed isolated admission and refusal tests before installation.

| Task | Invocation | Native receipt | Independent recheck |
| --- | --- | --- | --- |
| TASK-032, observation and disaster recovery | INV-000039 | VER-000115 | VER-000116 |
| TASK-037, isolated candidate dependency overlays | INV-000041 | VER-000119 | VER-000120 |

The first overlay audit omitted the required SHA-256 explanation. The
native retry preserved INV-000040 and VER-000118 and passed in generation
2 with the same execution policy. Unrelated task histories and existing
authored files retained their digests during the audits.

All 13 Phase 12B tasks are complete. The programme has 37 completions and
57 candidates. The restored assessment replay retained a single run in
disposable storage. Production and the dedicated backup drive were untouched.

## Mandatory downstream consumers, 17 December 2026

[Quality Manager qualification](../../quality_manager/docs/phase12/downstream-qualification.md)
at `d4a954c` built two isolated consumers and rejected incomplete or
invalid evidence. A superseding graph blocked candidate advancement.
Production coverage was 17,688 of 19,141 lines (92.40%).

Controller `5d7a689` checked the successful generation 2 overlay retry.
TASK-038 passed all seven gates in generation 1 with INV-000042,
VER-000122 and independent recheck VER-000123. Existing authored files
and unrelated task records retained their digests during the audit.
The programme has 38 completions and 56 candidates. TASK-12C-07 covers
dependency-aware scheduling. No production activation, candidate
integration or backup drive changes occurred.

## Dependency-aware portfolio scheduling, 17 December 2026

[Quality Manager scheduling](../../quality_manager/docs/phase12/portfolio-scheduling.md)
at `841f743` reserved overlapping project sets atomically. Independent work
ran while a blocked job stayed queued. The scripted dispatch preserved
the reservation. Restart retained exclusion and a new lease generation
kept old downstream evidence invalid. Production coverage was 17,898 of
19,376 lines (92.37%).

Controller `0bd6e1a` verified TASK-038 as the prerequisite. TASK-039
passed all seven gates on generation 1 with INV-000043, VER-000125 and
independent recheck VER-000126. Existing authored files and unrelated
task records retained their digests during the audit. The programme has
39 completions and 55 candidates. TASK-12C-08 covers dependency and impact
reporting. Production and the dedicated backup drive were untouched.

## Dependency state and candidate impact, 17 December 2026

[Quality Manager dependency reporting](../../quality_manager/docs/phase12/dependency-reports.md)
at `31a49bb` covered 18,121 of 19,606 production lines (92.42%). The CLI
reports stored graphs and checks current candidate impact against retained
consumer evidence. The two-consumer fixture refused a wrong candidate,
an incorrect qualification digest and released leases.

Controller `c1fcbd2` verified TASK-039 as the prerequisite. TASK-040
passed all seven gates on generation 1 with INV-000044, VER-000128 and
independent recheck VER-000129. Existing authored files and unrelated
task records retained their digests during the audit. The programme has
40 completions and 54 candidates. TASK-12C-09 covers dependency
orchestration across five repositories. Only the audit controller was
installed. Production and the dedicated backup drive were untouched.

## Dependency orchestration, 17 December 2026

[Quality Manager qualification](../../quality_manager/docs/phase12/dependency-orchestration.md)
at `b845752` covered 18,116 of 19,606 production lines (92.40%).
The five-owner tests covered cyclic pins, identity failures, isolated
consumer builds, a size regression and lease takeover during verification.
The replacement worker's receipt survived restart. The registered baseline
remained unchanged. The four upstream source inventories matched their
retained measurements.

Controller `35e9851` verified all eight prerequisites. TASK-041 passed
all seven gates on generation 1 with INV-000045, VER-000131 and independent
recheck VER-000132. Existing authored files and unrelated task records
retained their digests during the audit. Phase 12C is complete. The programme
has 41 completions and 53 candidates. TASK-12D-01 covers notifications
and severity. Only the audit controller was installed. Production and
the dedicated backup drive were untouched.

## Notification identities and severity, 17 December 2026

[Quality Manager notification contracts](../../quality_manager/docs/phase12/notification-identities.md)
at `04b4c2b` define eight event classes with stable identities and separate
evidence checks. All 71 AUnit tests passed. Production coverage reached
18,152 of 19,643 lines (92.40%). GCOV counted 36 of 37 notification lines.

Controller `161005b` checked TASK-020 and TASK-032. TASK-042 passed all
seven gates in generation 1 with INV-000046, VER-000134 and independent
recheck VER-000135. The programme has 42 completions and 52 candidates.
TASK-12D-02 covers inbox persistence. No notifications were sent and no
production services or backup drive contents changed.

## Durable notification inbox

[Quality Manager 12D-02](../../quality_manager/docs/phase12/notification-inbox.md) at `ccbe531`
passed all seven gates with INV-000047, VER-000137 and independent recheck VER-000138.
Production coverage was 18257/19754 (92.42%). The programme has 43 completions and 51 candidates.
All 72 AUnit tests passed. Concurrent retries retained one occurrence.\nRead-only restart preserved both messages and their evidence. No notifications were sent.

## Bounded notification delivery

[Quality Manager 12D-03](../../quality_manager/docs/phase12/notification-delivery.md) at `1708c5d`
passed all seven gates with INV-000048, VER-000140 and independent recheck VER-000141.
Production coverage was 18348/19851 (92.43%). The programme has 44 completions and 50 candidates.
All 72 AUnit tests passed. The 75-unit figure covers Quality Manager as a whole.
The delivery unit covered 89 of 95 lines. No external service was contacted.

## Local notification delivery

[Quality Manager 12D-04](../../quality_manager/docs/phase12/notification-local.md) at `90ac636`
passed all seven gates with INV-000049, VER-000143 and independent recheck VER-000144.
Production coverage was 18378/19881 (92.44%). The programme has 45 completions and 49 candidates.
All eleven actionable classes passed offline publication and 72 AUnit tests passed.
The deployment digest case passed separately and in the full rerun after fixture builds stopped.

## Optional notification transports

[Quality Manager 12D-05](../../quality_manager/docs/phase12/notification-transports.md) at `6a8f231`
passed all seven gates with INV-000050, VER-000146 and independent recheck VER-000147.
Production coverage was 18439/19945 (92.45%). The programme has 46 completions and 48 candidates.
All 72 AUnit tests passed. An isolated driver exercised three channel contracts.
Live delivery still requires an authorized deployment driver and independent policy verifier.

## Periodic success summaries

[Quality Manager 12D-06](../../quality_manager/docs/phase12/notification-summaries.md) at `8c29d60`
passed all seven gates with INV-000051, VER-000149 and independent recheck VER-000150.
Production coverage was 18476/19983 (92.46%). The programme has 47 completions and 47 candidates.
Reordered observations replayed after restart without duplicating either period.
The reporting owner supplies the complete closed batch. No scheduling was enabled.

## Notification controls

[Quality Manager 12D-07](../../quality_manager/docs/phase12/notification-controls.md) at `e439a07`
passed all seven gates with INV-000052, VER-000152 and independent recheck VER-000153.
Production coverage was 18567/20075 (92.49%). The programme has 48 completions and 46 candidates.
All 72 AUnit tests passed. Exact acknowledgement survived restart, preserved the
original observation and created neither approvals nor remediation work.

## Host and model resource capabilities

[Quality Manager 12D-08](../../quality_manager/docs/phase12/resource-capabilities.md) at `9eea9ce`
passed all seven gates with INV-000053, VER-000155 and independent recheck VER-000156.
Production coverage was 18625/20136 (92.49%). The programme has 49 completions and 45 candidates.
All 73 AUnit tests passed. Model Runner and Hostkit supplied observations.
The typed boundary grants no scheduling or production authority.

## Conservative capacity estimates

[Quality Manager 12D-09](../../quality_manager/docs/phase12/resource-estimates.md) at `0174da1`
passed all seven gates with INV-000054, VER-000158 and independent recheck VER-000159.
Production coverage was 18739/20245 (92.56%). The programme has 50 completions and 44 candidates.
All 74 AUnit tests passed. Missing or stale capacity defers work.\nThe estimate grants no lease or production authority.

## Atomic resource reservations

[Quality Manager 12D-10](../../quality_manager/docs/phase12/resource-reservations.md) at `8a3f11f`
passed all seven gates with INV-000055, VER-000161 and independent recheck VER-000162.
Production coverage was 18875/20393 (92.56%). The programme has 51 completions and 43 candidates.
All 75 AUnit tests passed after an inbox fixture rerun. Two simultaneous claims
for one available slot produced one durable fence. Restart preserved ownership.

## Resource-bounded scheduler admission

[Quality Manager 12D-11](../../quality_manager/docs/phase12/resource-admission.md) at `c3ed915`
passed all seven gates with INV-000056, VER-000164 and independent recheck VER-000165.
Production coverage was 18937/20464 (92.54%). The programme has 52 completions and 42 candidates.
All 76 AUnit tests passed. Bounded selection preserved worker limits and priority.
Production scheduling remains inactive.

## Deferred and cancelled work recovery

[Quality Manager 12D-12](../../quality_manager/docs/phase12/resource-recovery.md) at `9d38b38`
passed all seven gates with INV-000057, VER-000167 and independent recheck VER-000168.
Production coverage was 18965/20495 (92.53%). The programme has 53 completions and 41 candidates.
All 76 AUnit tests passed. Repeated reconciliation preserved one pending item.
Cancelled work remained absent after restart reconstruction.

## Inspecting resource decisions

[Quality Manager 12D-13](../../quality_manager/docs/phase12/resource-explanations.md) at `7654b6b`
passed all seven gates with INV-000058, VER-000170 and independent recheck VER-000171.
Production coverage was 19091/20630 (92.54%). The programme has 54 completions and 40 candidates.
All 76 AUnit tests passed. The read-only command inspected the decision and
released reservation together after reopening the coordinator.

## Service health decisions

[Quality Manager 12D-14](../../quality_manager/docs/phase12/service-health.md) at `5d71a4f`
passed all seven gates with INV-000059, VER-000173 and independent recheck VER-000174.
Production coverage was 19119/20659 (92.55%). The programme has 55 completions and 39 candidates.
All 77 AUnit tests passed. Model failure left independent assessment available.
Integrity failure prevented the health prerequisite for autonomous mutation.

## Independent coordinator supervision

[Quality Manager 12D-15](../../quality_manager/docs/phase12/independent-supervisor.md) at `e4b33e4`
passed all seven gates with INV-000060, VER-000176 and independent recheck VER-000177.
Production coverage was 19156/20697 (92.55%). The programme has 56 completions and 38 candidates.
All 77 AUnit tests passed. A fresh heartbeat did not hide an exited child.
The supervisor probe has no activation or restart authority.

## Health-gated scheduling

[Quality Manager 12D-16](../../quality_manager/docs/phase12/health-admission.md) at `399f9ec`
passed all seven gates with INV-000061, VER-000179 and independent recheck VER-000180.
Production coverage was 19193/20741 (92.54%). The programme has 57 completions and 37 candidates.
All 77 AUnit tests passed. A separate local inbox preserved the incidents.
Manual resume could not override a health failure.

## Operational supervision qualification

[Quality Manager 12D-17](../../quality_manager/docs/phase12/supervision-qualification.md) at `c1be4ef`
passed all seven gates with INV-000062, VER-000182 and independent recheck VER-000183.
Production coverage was 19193/20741 (92.54%). The programme has 58 completions and 36 candidates.
All 77 AUnit tests passed. All sixteen prerequisite audits were verified.
This completes Phase 12D without production or activation credit.

## Production qualification contract

[Quality Manager 12E-01](../../quality_manager/docs/phase12/qualification-contract.md) at `4da4bd6`
passed all seven gates with INV-000063, VER-000185 and independent recheck VER-000186.
Production coverage was 19229/20777 (92.55%). The programme has 59 completions and 35 candidates.
All 78 AUnit tests passed. The contract binds all five revisions and the approved
thresholds. No production observations or authority were inferred.

## Qualification workflow coordination

[Quality Manager 12E-02](../../quality_manager/docs/phase12/qualification-workflows.md) at `d055b51`
passed all seven gates with INV-000064, VER-000188 and independent recheck VER-000189.
Production coverage was 19292/20843 (92.56%). The programme has 60 completions and 34 candidates.
All 78 AUnit tests passed. Read-only coordination followed existing campaign work and resolved
release execution and verification evidence. Changed policy was refused. No operational credit.

## Immutable qualification stages

[Quality Manager 12E-03](../../quality_manager/docs/phase12/qualification-stages.md) at `fdb49af`
passed all seven gates with INV-000065, VER-000191 and independent recheck VER-000192.
Production coverage was 19346/20898 (92.57%). The programme has 61 completions and 33 candidates.
All 78 AUnit tests passed. The full chain survived a read-only restart.
Replay substitution and unbound stages were refused. No operational credit.

## Authoritative qualification metrics

[Quality Manager 12E-04](../../quality_manager/docs/phase12/qualification-metrics.md) at `c645911`
passed all seven gates with INV-000066, VER-000194 and independent recheck VER-000195.
Production coverage was 19446/21001 (92.60%). The programme has 62 completions and 32 candidates.
All 78 AUnit tests passed. Signed ledger tests covered the exact availability boundary,
replay, manual totals and changed authority. Temporary keys have no production authority.

## Signed qualification reports

[Quality Manager 12E-05](../../quality_manager/docs/phase12/qualification-reports.md) at `912c08a`
passed all seven gates with INV-000067, VER-000197 and independent recheck VER-000198.
Production coverage was 19503/21061 (92.60%). The programme has 63 completions and 31 candidates.
All 78 AUnit tests passed. The verifier rejected even a validly signed substitute report.
No production service or private operating key was used.

## Production baseline preflight

TASK-064 remains pending. The original observation timer has been replaced by
the supervised assessment and planning timer. Five projects
are registered. All five produced baseline requests with the separately installed
Ada Quality `f947bcc`. Quality Manager `8c69384` registered the existing
Model Runner and Quality Manager workflows. Replay preserved the database.
The [three initialization plans](../../quality_manager/docs/phase12/workflow-operator.md)
were signed and applied. All five workflows are registered. The dedicated
drive retained one verified coordinated backup after recovery from a stale
Git commit graph. See the
[supervised maintenance preflight](../../quality_manager/docs/phase12/supervised-maintenance.md).
The first supervised start accepted its deployment inspection and reported an
empty signed queue. Execution requests are refused. No assessment, remediation
or scheduled qualification credit follows from service activation.
