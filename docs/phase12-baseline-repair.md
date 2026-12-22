# Phase 12 baseline repair

This work addresses the Model Runner failures observed by Quality Manager's TASK-1200-03 at
`f88d6ffed848ca26234405ff7dec1c68757bbdda`. The baseline's 1,099 passing AUnit tests were not a passing
release gate: its repository stage reported 53 failures. Native task `TASK-058` tracks this repair.

## Current qualification

The retained qualification for production commit `53bc1c678a75b8194ad5ba62d9d8f2c12f0b8363` meets
the original 90% production-line requirement: **151,770 / 168,597 lines (90.0194%)**, across all 595
selected Linux production sources. The inventory includes 258 required production objects and 390 compiled
objects. All 666 production source hashes still match the coverage manifest on 12 December 2026.
Independent sums of both the per-file and emitted-line inventories reproduce the recorded totals.
The earlier below-threshold measurements below remain historical observations.

Native project verification `VER-000011` retained the complete release gate on that commit: **1,223/1,223
AUnit cases**, **35,127 repository checks**, all **227,688 conformance sequences** with no tolerance
failures, fixture mutation, the long container/text fuzz campaigns and the aggregate checker's self-test pass.
Its suite uses 254.70 CPU-seconds against the unchanged 300-second bound. Shader recompilation comparison
was explicitly skipped because that run did not find glslang 16 and the SPIR-V tools; the release log
retains this limitation.

The [qualification index](phase12-baseline-qualification.json) records exact report, source-manifest and
execution-log digests. The complete raw records remain under
`artifacts/inkling2/obj/phase12-binary-order-20261210/`, which is ignored local evidence rather than a
tracked dependency. The [frozen CPU comparison](phase12-final-no-adapter-evidence.json) and real Qwen4
headless edit/replay proof are separate receipts. The CPU comparison belongs to its recorded `76d4423f`
source snapshot; the later binary-fixture ordering repair does not change its measured inference sources.

`VER-000011` is project-level verification; it does not itself close `TASK-058`. Use `/task audit TASK-058`
for the native task's completion and task-scoped checks. The task's original history includes an interrupted
manual handover. The supported completion command is `/task complete TASK-058`; it preserves failed attempts.
The 12 December recheck validates the runner and test harness with warnings as errors using private dependency
directories, then runs the full suite in the normal user namespace. Both builds and the complete suite are
required profile checks. Isolating only the builds avoids shared coverage-instrumented archives while letting
the tests exercise their own filesystem confinement. Build, check and reconciliation logs are retained under
`artifacts/inkling2/obj/phase12-task058-closure-20261212/`.
The `checks` profile explicitly allows 7,200 seconds, as the existing baseline profile does, after
`VER-000015` exhausted the implicit 600-second command deadline while the suite was still progressing.
This is the execution allowance for the full check, not a new suite timing qualification: the release
gate's 300 CPU-second suite limit, 90% coverage floor and 1.05 paired-performance limits still apply.
`VER-000016` retains the 1,220/1,223 run inside the outer build namespace. Its three confinement failures
each pass when rerun in the normal user namespace, with their original assertions and protections.

## Repair history

The host backend now supplies wide-vector and byte-product capability decisions to the numerical kernels
before evaluation. Kernels do not query the host. Session planning and opening expose an explicit
`Query_Rows` argument through overloads; sixteen is supported and other values fail before allocation.
The original public profiles, including access-to-subprogram compatibility, retain eight rows.
The experimental `MODEL_RUNNER_INKLING_QUERY_TILE` environment variable is replaced by this argument,
so memory planning and allocation use the same caller-supplied setting.

Agent generation metrics are delivered through the optional `Observer.On_Generation` callback. The CLI
observer retains `MODEL_RUNNER_REPORT_SETTINGS` output, including the original counters and hashes.
The library itself performs no terminal I/O for that reporting setting. Scripted replies do not manufacture
sampled-generation measurements. Existing observers inherit a null callback.

The test host directory owns C99 numerical-reference bindings. IEEE NaN and infinity inputs remain part
of the independent reference tests. Public inspection APIs have parameter and return documentation;
the CLI tool registry and library-surface inventory match their implemented operations. Shader digest
checks now validate every packed-attention and grouped-reference specialization against its source.

Repository inventory skips the ignored native `.model_runner` runtime tree just as it skips other build
state. The two oversized historical proof logs are losslessly recompressed, with decoded SHA-256 identities
recorded alongside their compressed checksums. The existing two-MiB limit is unchanged.

Compilation evidence is read from development, release and validation object directories. Every eligible
unit must still have evidence no older than its source and project switches. A log without an `.ali` is
not compilation evidence, and compiled units without matched source remain a failure.

Running both the runner and tests in validation mode exposed nine additional failures that the usual
release-engine test build did not show. Bit inspection and raw GGUF/quantization decoding now preserve
the IEEE encodings their contracts admit, including NaNs and infinities, until the appropriate admission
check classifies them. Validity suppression is confined to representation-transfer boundaries; range,
bounds and overflow checks remain enabled. Packing and batched rotation instead inspect integer
representations before admitting values as finite floating-point operands.

Coverage builds use isolated object directories and `-Og`, with atomic GCC counters. The generic assembly
specializations rely on the supported optimization profiles to eliminate code for unavailable instruction
sets; `-O0` cannot compile those unreachable assembly bodies for baseline targets. This limitation is
recorded rather than enabling unsupported instructions globally. Two legacy array aggregates exposed by
the attempted unoptimized build were updated to Ada 2022 bracket syntax without changing their values.

## Verification

The targeted native Inkling suite passes 67/67 tests, including exact sixteen/eight-query comparisons,
memory-plan sizing, unsupported query-tile rejection and independent C99 arithmetic references.
The agent-loop suite passes 10/10 tests, including actual sampled-generation observer identities and
the absence of generation callbacks for scripted replies.
The strict GGUF suite passes 88/88 tests after the representation-boundary repairs.

The final runner and test sources compile with warnings treated as errors. The instrumented complete
suite ran 1,099 cases: 1,098 passed, with its single failure caused by the synthetic warning fixture left
by an earlier binary. The cleanup repair subsequently passes all 11 release-gate cases. The additional
CLI subprocess run passes 142/142 cases with the instrumented runner, and the ordinary binary was restored
and checked against its original SHA-256 identity.

GCC 15.2 reports 129,633 covered lines out of 163,639 production executable lines, or **79.22%**. The project
selects 586 physical production Ada sources on Linux; 499 appear in executable coverage records and the
other 87 are specifications without emitted line records. Unexecuted compiler-emitted lines remain in
the denominator. This measurement does **not** meet the Phase 12 ninety-percent gate. The main gaps are
CLI task rendering, bootstrap, intent and work interfaces, configuration and device paths. Task TASK-058
must remain open until the required coverage is established; a passing release checker is a separate result.

The [fresh paired CPU measurement](phase12-no-adapter-evidence.json) retains all 28 fixed-work samples.
Both batches pass the unchanged 1.05 prompt/decode ratio gates, every output digest matches, and the
source, dependency, binary and input identities were reverified. The historical source stays unchanged;
a separate build copy records the kernel compiler-policy override needed to match the candidate.
The active measurement fingerprint is updated only after this successful campaign.

GNATdoc generates public documentation using `--style leading`. The final audit also exposes existing
undocumented owner entities and fields (3,603 owner warnings), as
well as dependency warnings. It must not be reported as a warning-free documentation audit.

The first full native release run is retained as `VER-000001` with result `RES-E158E5FC3185EBF5`.
All 1,099 AUnit cases and 34,555 repository checks pass. Numerical conformance passes 227,688 sequences
across 32 architectures, 28 formats and six shapes, with zero disagreements or refusals. Fixture sensitivity
checks 79,875 tensors with zero unread, unwanted or refused fixtures. The long standalone campaign passes
2,000 container cases and 8,000 text cases with zero escaped, internal or undocumented outcomes.

That native release run **fails**: the suite consumes 264.09 CPU-seconds against its unchanged 140-second
bound on a quiet host. Its evidence also identifies generated Alire configuration changes during the build.
The checker now explicitly builds both runner and tests in validation mode, including the runner dependency;
this enforces warnings as errors without relaxing the timing limits. It requires a fresh run after prebuilding
the profiles. These results do not establish production qualification.

## Strict long-campaign regression

The stronger checker completed on 4 December as native `VER-000002` with `passed=FALSE`.
All 1,099 AUnit cases and 34,555 repository checks passed, as did 227,688 conformance sequences
and 79,875 fixture tensors. Its load rule deferred the suite/repository timing verdicts; this
does not resolve the previous quiet-host timing failure. The long container campaign instead
found an internal fault at seed 1 case 275. The full exported failed-run log has SHA-256
`e0dd62d5459368c70da164a84b8f85ea1b18e7978a752079089ea3eb44f0e543`.

The deterministic strict reproducer returned `INTERNAL_FAULT`. Debugger inspection found a NaN
in the first layer's residual, followed by validity exceptions in normalization and the next
SIMD product. The inference loop now rejects a non-finite host residual at the layer boundary
with `Tensor_Non_Finite_Value`, fails the session and leaves the context position uncommitted.
A carried device row is not certified from the host's stale copy. `Kernels.All_Finite` now also
allows IEEE classification in scalar tails without a preceding validity exception; bounds,
range and overflow checks remain enabled.

The strict validation build succeeds. All 88 GGUF AUnit cases pass, including the exact seed/case
and finite/infinity/quiet-NaN/signalling-NaN classification at every position of lengths 1 through 17.
The mutation corpus now asserts zero internal faults as well as zero escaped exceptions and
invalid accepted containers. The unchanged 2,000-container campaign passes with zero internal,
escaped, invalid or slow outcomes, 1,211 prepared models and 1,203 successful forward passes.
The formerly internal outcome is a controlled refusal, not an additional successful inference.
The accompanying 8,000-case text campaign also passes.

The subsequent full strict AUnit run passes 1,099/1,099 cases, with zero failed assertions or
unexpected errors. Commands run from `tests/`:

```text
alr build --validation --profiles=model_runner=validation
./bin/tests test --only 'gguf container'
./bin/tests fuzz --seed 1 --cases 2000
/usr/bin/time -v ./bin/tests test --timed
```

The full suite log has SHA-256
`c74de900268685e685b0a58c6c88848e1e8dd939374a21904615c5d71246d962`.
The external timing diagnostic reports 490.93 seconds wall time and 346.00 seconds aggregate
user/system CPU time. It is not the aggregate checker's stage-timing verdict and does not resolve
the unchanged 140-second gate.

These are targeted regression results. The earlier 79.22% coverage measurement predates the
new residual guard and cannot establish coverage of its new lines. Native `TASK-058` remains
open; release timing, complete current coverage, documentation and the full release gate still
need qualification. No public API, schema, authorization or threshold changes are introduced by
this residual repair.

The post-repair `./bin/tests check --repository` rejects the active `no_adapter` measurement
fingerprint because the inference sources changed. Its previous 28-run evidence is preserved;
the ledger must not simply be rebound to the new source. Rerun the frozen matched CPU protocol
and reverify every output, source, input and binary identity before updating that record.
The command exits 1 with 34,555 checks and that single failure. Its timing verdict is deferred
under the unchanged load rule; no timing pass is claimed.

## Continued current-source repair and documentation

The CPU pool now bounds both ordinary idle spinning and the extended wait requested by `Rouse`, preserving the
existing publication and wakeup protocol. The new idle regression proves parking without `Rest` and subsequent
exact work completion. Small shared dispatches use the calling task below the arithmetic crossover while retaining
closed-pool and failed-worker refusals; explicit parallel product operations retain their team behavior. All 106
backend cases pass. `Processor_Seconds_Of` reads Linux `/proc` user and system fields 14 and 15, with malformed,
negative, fractional and parenthesized-command cases. Earlier undercounted costs are not reinterpreted as passes.
Campaign file hashes use the supported streamed CryptoLib SHA-256 implementation with independent padding and
binary-length vectors. Executable identity is cached only through the existing immutable program-stamp API.

Repository scanning retains every original subject and assertion. Exact substring matching uses a bounded search,
quoted-substring visitation preserves overlapping spans, and immutable body aggregation avoids repeated copies.
A diagnostic repository scan consumes 100.24 CPU-seconds against its unchanged 195-second bound, but still fails
stale performance evidence and the then-present duplicate dependency object inventory. The separately generated
object trees are retained in quarantine; no allowlist or gate is relaxed. Full release qualification remains open.

The first private instrumented full suite reports 1,102/1,105 with three fixture assertion failures and no unexpected
errors. The failures are traced to `/tmp` confinement mount assumptions and an inherited command-reader project.
Explicit read-only binding of the host marker retains all confinement assertions; valid task fixtures are created
through supported native APIs. Campaign and learning groups pass 11/11 each and the tools group passes 39/39.
Its failed coverage reconciliation remains 130,671/163,668 emitted production lines (79.84%), with all 586 selected
physical Ada sources retained. The summary and raw object records are preserved separately before later measurement.

New actual-CLI regressions reopen native state to check intent revisions, links and lifecycle, task-tree splitting,
independent child approvals and rehoming of open work. Document-format regressions expose an importer defect:
AsciiDoc header roles were discarded and a final cell without a closing bar was dropped. Shared bounded cell parsing
now preserves the final cell and header roles and clears roles between tables. All three format cases pass and the
full framework group passes 160/160. The framework log has SHA-256
`7e1441dec7b1196933519e91067b40d44d9cf976792a87aab74eb1572bafde6f`.
Fresh full-suite qualification and current-source coverage remain required after the importer change.

The public GNATdoc audit now exits zero with no authored-source warnings. Eleven warnings concern generated Alire
configuration. All 222 public library specifications have nonempty generated pages; the configured public mode
classifies 34 private library units separately. Seven retained frontend errors concern private protected/task
declarations after the visible APIs. This is not a warning-free audit of generated or private declarations.
The complete audit log has SHA-256 `d5082d2fc2ba93b485fde762c7551edfce01fb5af054b40107b09bfcb777b72c` and its
page/error inventory has SHA-256 `c053270630e5c8eb35d9b6bad5b98447e3d8c6cbb27e46e743a7507747acf1e6`.
The final documentation batch preserves every declaration/body token; nine private instantiations put documentation
between the private keyword and package declaration for the extractor. The unchanged forced owner validation build
passes with no owner warnings; existing database dependency warnings remain separately visible. Its log has SHA-256
`605d46d20432906f631c071bec59ba32e7b7835f65abec12c460322d27edeb68`.
All 257 audited specification/main inputs match the owner byte for byte. Their binding inventory has SHA-256
`ae3bef97a13b5ac20622209a038dff3e8e2757bd25fa5038d161e6fb6f915274`.

An isolated scalar attention-scoring experiment passes all 67 native Inkling cases. Its log has SHA-256
`2dbaa57ce6b4c86c2855dfca0ff0824e0a33ba6e1cf229ddb1a48a754465d167`. Concurrent validation load makes its timing
unqualified. It remains outside the owner tree while a constrained-array refinement is tested. The independent
full instrumented numerical conformance sweep is running. Neither these experiments nor the public documentation
work resolves the 90% coverage, 140-second suite CPU bound, frozen matched performance protocol or native release gate.
Three final tuning descriptions clarify counts, attention target workgroups and positions per slice without changing
declaration tokens or line counts. The repeated complete audit retains zero authored-source warnings, 11 generated
configuration warnings and the same seven private-declaration frontend errors. Its final log has SHA-256
`2e9abf24e6f9575293feb6e1adc9b0343c02d8f1085498873ba6bed3410f6620`; the unchanged page/error inventory remains
`c053270630e5c8eb35d9b6bad5b98447e3d8c6cbb27e46e743a7507747acf1e6`. The final 257-input owner binding has SHA-256
`3ec2934a5e3bc6d4061bfb82bef605fb7fe670cedb98f6dbc4acd70ce903c7d3`; the earlier binding is retained separately.
The subsequent strict owner build passes with log SHA-256
`7d667b232cb7448be0c984e1b6db5fc3a8eb718509f789b722615d1d648a6a3b`.

Three further actual-command regressions cover work selection and refusal without implicit approval or retry,
atomic confirmed configuration changes and executable admission, and decision/instruction standing. Reopened native
state proves that accepted decisions govern settings, unaccepted decisions do not apply, instructions cannot grant
permissions or configure settings, and withdrawal remains idempotent. All 163 framework cases pass in the isolated
native harness; its full log has SHA-256 `15e3df124fdd378ea16414dfd5ca7d27728ea572b477e5e20600b2c53c896de4`.
These tests are applied to the owner; full current-owner qualification remains pending.

The constrained-array scoring experiment passes all 67 native Inkling cases and the complete independent native
numerical sweep: 227,688 sequences, 6,056,520 checked logits, zero values outside tolerance, refusals or unlearned
cases. Its 11,423 declared non-applicable cases remain visible across the unchanged 32 architectures, 28 formats
and six shapes. The full sweep log has SHA-256
`85827ad6df7f42bd989e7ed640e0d0bcf64fc0f31fb34f36c13ab2b362cf99d6`.
This establishes numerical conformance of the private experiment. Concurrent load prevents performance qualification;
the experiment is not applied to the owner. The separate instrumented sweep remains in progress.
The final strict owner harness build passes in 339.47 seconds; its log has SHA-256
`bc9d8b1c12d4e9ff6ec4fd484fc17896f16ba7c13e5e5444200ffc4e77bb9d05`. Its subsequent complete suite runs 1,113
cases with 1,111 passing and two assertion failures in CLI initialization and reranking. Another suite is observed
using the same checkout and fixed fixture paths. The failed result is retained with log SHA-256
`d56e1e278fdcbafd9cc63566a78eff4c0fb0e3cc9a63a91afa287fc979fb0d9c`; it is not qualified. Both failed cases pass
with byte-identical current binaries in a private source copy, and a complete isolated rerun is underway. All 586
selected production sources match the owner; that binding has SHA-256
`b7336cf0ea1c1ae184a8dbddab909dff27db88068a6eeca4b8b9b5d04765f3a8`.

A bounded real-model native headless-work proof passes on an explicitly requested passage edit. The local Qwen3
8B Q4_K_M model is 5,027,783,488 bytes with SHA-256
`d98cdcbd03e17ce47681435b5150e34c1417f50b5c0019dd560e4882c5745785`. The actual adapter executes one model-issued
edit of `src/calculator.adb`, changing subtraction to addition. Its native independent `VER-000001` passes and the
fixture task reaches `complete`. A separately invoked strict Alire oracle fails on the original broken source and
passes after the model edit: 1,089 addition pairs, both integer boundary identities and both overflow refusals.
The model may write only that body; the interface, oracle, GPR, Alire manifest/lock, settings, binary and model retain
their before/after hashes. The protected binding has SHA-256
`32989cd9c08abbf0ef40dae7ff2b5fbc71f300a178492ea84ce9863adb954e50`.

Exact canonical replay returns the same successful bytes with one invocation retained. Changing the timeout under
the same operation identity is refused with `MR-FRAMEWORK-0012` and creates no second invocation. The successful
outcome has SHA-256 `d64722c411653d68c37f31ba6e70803a55ada273e6b80a2f83a9f949004c6697`; the native fixture receipt
has SHA-256 `185924c324915e2ee7d55cda0b39de09d04a84d7d5d231561bde312670f0cacb`. Three earlier real-model failures
remain retained: two small-model search loops and one larger-model invalid-reference/unexecuted-text response.
All three preserve the protected inputs. This is a bounded passage-edit proof, not a general coding-quality claim
or the runner's aggregate release receipt. Two unrelated Alire temporary-toolchain warnings remain visible.
The proof report has SHA-256 `2d0d424ba210b741bfa7c8b562a7c47b70e6820dacf2d96c058273d2ae18139d`; the retained
archive, including the public-API Ada fixture setup source, has SHA-256
`cb1a32529894a3cd09768174638b22be80b89aaddc97b65b0d522ef8a0707d52`.
The older instrumented conformance sweep finishes successfully: 227,688 sequences, 6,056,520 compared logits and
zero outside tolerance, refused or unlearned cases. Its full log has SHA-256
`aae337fe3ab67dc5bee04bf76bb8e5f5ea6178c6d98089aa854dbf62a38a2e88`. Cumulative reconciliation retains all 586
eligible physical sources and 380 object notes, including harness instantiations: 131,608/163,675 lines (80.41%).
The summary and raw records have SHA-256 `823bb70a95e8d197fa046a1dd3d8b70475efd847baf588c34b00678a9562bf22` and
`178cfbb24c98e68885033a5a5ee142af66c6783a07276bcfd3651cf6f4a52fba`. This remains below the unchanged 90% gate
and does not substitute for the final-source campaign now being built separately.

The first isolated complete suite passes 1,112/1,113 with no assertion failures and one setup error: the stack-frame
check cannot search the omitted root `obj` metadata. Its failed log has SHA-256
`5e75b8c5375ce244332645a5fbe7f041b17abef25943fbcd53fdbff26693a0d4`. The actual compiler frame, ALI and diagnostic
records are copied from the owning build and archived; the unchanged stack-frame check passes. A second complete
isolated run retains that metadata. Its result remains pending. The 586-source binding still matches exactly.
The second complete isolated native run passes all 1,113 cases with zero failed assertions or unexpected errors.
Its complete log has SHA-256 `93c9dcbeabd505497e8a611a2e653e5a89f99e8ea7434e8d1b17c0bc094f7357`. All 586 production
source identities still match the owner and the before-run binding. Runner and harness binary SHA-256 values remain
`3769595f488a3045f6c1325aeb8c5e12c795293613ffa08feb3b82034439fe75` and
`2ac4f8cbf7542056f1af78b121cf2c52262ccac92bf6abfb4be0e9f46db6f949`; both binaries and compiler metadata are
archived. This resolves the isolated functional-suite result, without claiming a quiet timing or aggregate release
pass. The separately relocated final-source instrumented runner builds successfully; its build log has SHA-256
`1f70d46871b07f9d129a1d747db5eaf17c680c5f9740827e64ed2a92c551273f`.
Two further command regressions pass all 165 framework cases on the host. Inspection queries preserve source,
configuration, requirement standing and task approval while following the actual repository graph. Evidence views
retain invocation, agent, context and verification identities, including normalized identifiers and explicit opt-in
for large payloads. The full framework log has SHA-256
`1bc2ef3b501d16b15079f4a90bd8dba81bbbe75104d5457b38e296119b25f7c0`; the owner strict harness build passes with
SHA-256 `b32f903da64d4ae24e673287bc7cc6e799b2ac833dd09f68b916f1bf5e6b01a7`. The earlier sandboxed group run's
bubblewrap namespace failure is retained separately; the host rerun uses the unchanged confinement assertions.

Five independently registered workflow cases also pass: manual workspace integration, preservation and explicit
resolution of conflicting edits, evidence-preserving issue dismissal/restoration, read-only completion, and repair
after failed verification. The failed check remains false after the separate passing retry; an ineligible verify
command creates no evidence. Completion preserves candidate approval, permissions and source across quoted and
tab-separated paths. Their log has SHA-256
`4e83277c19c4a8643ae6cf15e45a43af42c5006cdd6aeab4d9c8bd09082c621e`. The owner strict build passes in 13.21 seconds
with log SHA-256 `bd758650d4960913fda60bf4c9951ff708f21383c8cb4a75e7d47696640f0aea`. The current suite has 1,120
registered cases; its complete native and instrumented runs are pending in separate locked execution copies.

The instrumented small-model work probe reaches its declared 600-second limit, retains the blocked native outcome
and leaves its source unchanged. Its eight protected input hashes still match, with binding SHA-256
`f21a26e7f0cca9a6cc504d829d0770a46d69c08654a9c3208549eb98bee83a90`. This contributes timeout-path diagnostics,
not a completed-model claim. The separately successful ordinary 8B proof above remains distinct.

Another instrumented validation process is observed using the same earlier counter tree. The affected attempts and
partial logs are retained as diagnostics; their counters are not qualification evidence. A new fully relocated build
uses the compiler-supported `-fprofile-dir=.../counters/%p`, with atomic updates and a separate launch lock. The 586
production source hashes remain identical. Its runner build log has SHA-256
`88a391c3331590661b79f4209f69785ac3a12c1a93e8884b3d0f9474283013ef`; the harness build log has SHA-256
`cf4e6c7867e91da4296c15e0ca78b0b425612236ec86f59cfbbb02ed5d724611`. A copied version-probe counter/note pair is
successfully parsed by pinned gcov 15.2.0 without diagnostics. No source population, threshold or native execution
permission is reduced to accommodate instrumentation.

The complete isolated native suite with the first five workflow cases passes all 1,120 tests, with zero failed
assertions or unexpected errors. Its full log has SHA-256
`740ecc3d8850ba969a980fb3b080761aee3d0a8424356de0bdcf65c82aaa038b`. The before/after 586-source binding remains
`b7336cf0ea1c1ae184a8dbddab909dff27db88068a6eeca4b8b9b5d04765f3a8`; runner and harness hashes remain
`3769595f488a3045f6c1325aeb8c5e12c795293613ffa08feb3b82034439fe75` and
`fb7aabb47219b79992e0165dcb9d4107814bdb6e8385cf96d4a8b1de46ae71cd`. This is a functional result; quiet CPU
and aggregate release qualification remain open.

Three additional workflow cases exercise bootstrap candidate preservation, recovery of discarded work without
implicit approval, and manual completion with independent checks. All eight workflow cases pass in the private
native harness, with log SHA-256 `80a19f3f0209deea978bf2fa1f9a44bb3a780373f62cf7fc420ef35de79a1d70`.
The manual-completion case retains a failed verification, requires a new passing verification after human repair,
and checks that no model invocation is invented. These tests are now applied to the owner. An intermediate strict
build observed an incomplete concurrent CLI test edit and failed; the subsequent unchanged strict build passes in
132.40 seconds with log SHA-256 `eb8534033ac9e36d6d35c7e97915ab097f3b9639f77d7ffa5ca8c58be1e9a0c5`.
That build precedes the final manual-completion case; its updated owner build and the counter-isolated instrumented
suite remain in progress. No failing receipt or gate has been discarded.

The counter-isolated complete instrumented suite passes all 1,120 cases with zero failed assertions or unexpected
errors; its complete log has SHA-256 `3424c3730ec60d4bd60c0bee20e4ed68e05898e7cc83751608b376017e109b7e`.
The post-run production binding remains `b7336cf0ea1c1ae184a8dbddab909dff27db88068a6eeca4b8b9b5d04765f3a8`.
A separate small driver using the same frozen instrumented library passes all eight current workflow regressions;
its log has SHA-256 `edad50ce0b6281f03c3a112b35006515146e19e256c76e528baef83f3f9bb607` and its binary has SHA-256
`a62e130ed9e38e97c4e076f63d909050b694c0c0cc6e708931b12b49010062da`. The owner strict build including the eighth
workflow case passes in 276.00 seconds, with log SHA-256
`c1404f6adfab102901e8d16f550ec963888136fe5f2157db2b2a1163edf9ecd1`. Current coverage reconciliation remains
pending; neither a 90% result nor a quiet timing result follows from these functional passes.

A further picture-history regression passes, together with all 19 native vision cases. The full group log has
SHA-256 `28605756fc619f9f2e091105dc26548497deb865336460d48163e75c640a3cb7`. Gathered rows match the existing
independent binary64 projector reference. Repeated history performs no duplicate encoding; appended parts retain
order; count overflow, missing images, cancellation and repeated cleanup retain the stated boundaries. The test
supplies vocabulary and embedding metadata through public model dispatch and runs the real projector; it is an
image-processing boundary test, not a text-inference proof. The separate genuine 8B work proof remains distinct.
The new test is applied to the owner, with strict owner compilation and instrumented execution to follow.

The first reconciled counter-isolated current-source measurement covers 133,287/163,675 production lines (81.4339%).
All 586 eligible sources, 386 object notes and 55 process directories are retained. The summary and raw records have
SHA-256 `3534607ff56a19132d596529a6c44b0b5060245277dd7b58b8f32febd47875a3` and
`f6a53378b919e15b3101a506258c119cfda58790d05d91f2a505191f3dd4cb4c`. Specification-only notes with no functions
retain gcov diagnostics; no emitted executable source lines are excluded. This remains below the unchanged 90%
requirement. The complete unchanged numerical conformance population is now running against that same frozen
instrumented engine.

A newer isolated native run reports 1,124/1,125 with one assertion failure in the newly added CLI agent lifecycle
case and no unexpected errors. Its failed log has SHA-256
`c85ca08db80034e0e030de7c3a6e77bf07c07d3f3a345a58dee105f97c34a9ad`. Production source binding remains unchanged.
The generated model's token and actual trace name `list_directory`, which the native tool registry correctly refuses;
the copied test source already names `calculator`. This demonstrates a stale compiled test fixture during concurrent
checkout changes. That binary/source pair cannot qualify the current harness. Preserve its failure and rebuild the
current strict harness before testing the supported calculator fixture. The earlier coherent 1,120-case native and
instrumented results remain separate evidence.

The freshly built complete isolated native suite passes all 1,127 cases with zero failed assertions or unexpected
errors. Its complete log has SHA-256 `44848189adf48119093e991ec711a724744d92bfe499d1aef668f886e5bfb532`.
The runner and harness remain byte-identical before/after, with SHA-256
`6664d5094c2b74ea543ce95d5bbc02a27a6eb494b5192094a66e59e8b83c3006` and
`b66e6ac9bcc207001f5b6341ebee0c64aa559347920615073b0965c194487658`.
The 586-source binding remains `b7336cf0ea1c1ae184a8dbddab909dff27db88068a6eeca4b8b9b5d04765f3a8`.
The supported calculator lifecycle case also passes independently, with log SHA-256
`9e9192a128cb42ae30357fb52c7c9196324c9480f6373cc2aa3ac8f6c44ee3f0`; its generated model actually names
`calculator`. The stale-binary failure above remains preserved. The strict owner build for the picture case passes
in 303.70 seconds, with log SHA-256 `075e9f6c6553a8f6b6ac933dd101dccc6632d1e09f5630f27fe73bcfebbdeca4`.
This functional pass does not resolve quiet CPU timing or the aggregate release gate.

A ninth workflow case subsequently passes through the actual native headless subprocess, using a deterministic tiny
model. Its done reply cannot bypass the failing independent oracle. After an explicit human repair and approval,
the separate passing verification permits completion; the original failed evidence remains unchanged. Exact replay
returns the same persisted bytes without another inference; a different timeout under the same operation identity is
refused. All nine workflow cases pass, with log SHA-256
`f1eafc677f5a6bcd2007cae50d5983e20ca0a6d2a85e7c039da110233d7422c4`. The applied owner strict build passes in
17.54 seconds, with SHA-256 `3b30d8de5967e9846dd484aa8c42a1e85a6c57ba1fb3119ce00ee8f094b5b471`. This later
case is targeted evidence beyond the preceding complete 1,127-case run. It is not a replacement for the separate
required 8B model proof.

The supplementary instrumented driver passes all nine workflow cases plus the three new framework catalog,
configuration-validation and malformed-command cases. Its nine-case log has SHA-256
`7698f63d4dcf4b3ee1d220db1554857d58691bda0d904ee7c64b2680fe416c66`. The complete 19-case instrumented vision
group passes with log SHA-256 `1e81851b6b86e8629b3b192699ad91110192e8cb2cf8922001783d8b70b477b6`. Supplementary
units have separate object paths; all frozen production note hashes still match. A path audit finds no discarded
aliases for selected physical production sources; the sole other matching filename is the test-only library_surface
unit. Numerical conformance remains in progress; cumulative coverage must be reconciled after all writers finish.

Two further workflow cases validate bulk manual completion and approval across registers. Completion orders
prerequisites first, stops at the first independently failed project check, leaves undecided candidates untouched,
and preserves the failed verification after a human repair and separate passing checks. Ambiguous numeric approval
changes no standing; task-scoped rejection leaves requirements pending; global approval retains explicit rejection
until reconsideration. Neither path invokes an agent or fabricates verification. All 11 privately staged workflow
cases pass, with log SHA-256 `207da040f8d63e8c5c8720c65ee242547a2f9dc6caca3c49913613b8c9dd0c58`.

The applied changes preserve the concurrent batch-work, refusal-message and automatic-integration additions.
The merged 14-case native group passes with log SHA-256
`e5c52b9476e5ee1fb2c3bceae6dba4ab91131acb97dfdcc4b219f0a9e975dccc`. Its strict owner build passes in 26.84 seconds,
with log SHA-256 `ea710266958da1431654cd4325fe1bec009bbd3856af7873adb98d0bc64a084f`.
The separate 14-case instrumented group also passes, using its own object tree and the unchanged frozen production
library. Current cumulative coverage remains unqualified until the full conformance run and final reconciliation
finish. The final-source performance probe is being built with the frozen comparison's release engine configuration;
no timing samples are collected while competing validation work is active.

The actual terminal-form regression passes: a task-approval command pasted into the title field is refused without
executing it, cancelling a required field creates nothing, and valid entry preserves the chosen kind, title, notes
and candidate standing. Configuration, source and invocation history remain unchanged. The individual native log
has SHA-256 88276f36d2b38832434b3e7e91e56e26b6a1412b465f7f26c38dcb3ba488780a. All 15 staged workflow cases
pass with log SHA-256 c1303069925fa963188ef547f9bced18fab71d0e7dc7b5bbc2d6677846f438f1.

The current merged 16-case group also includes the permission-boundary diagnostics. Strict compilation found two
malformed Ada string literals in that concurrent addition; only their quote syntax was corrected. The strict build
then passes in 15.35 seconds, with log SHA-256 8623387d23fd77a8b78efbfa030d376609af79430f5923a9ccf173ffd5d3ae35.
All 16 native cases pass with log SHA-256 8ddaab953a3540db549fd042c920ae40c1f8063a4238a064ac14650ff57703e9.
All 16 instrumented cases pass too, using the existing source-bound test executable for terminal helper mode; the
complete log has SHA-256 3b7d083e4bd412de3ccf443f86a67b57cf66625e2be4d4baa753dc2c7b1370df.

A further source-evidence regression exposes an actual manual-completion defect. The independent verification is
recorded in generation zero; the completion transaction moves the task to generation one and retains that exact
receipt, but applicability immediately rejects it as belonging to an earlier attempt. The failed baseline logs and
original records are retained. The private repair recognizes only the passing receipt explicitly retained by the
completed manual handover, across exactly one generation. All repository, definition, configuration, environment,
tool and authority checks still run. It does not rewrite a receipt or change execution generation advancement.

The strengthened private regression passes, with log SHA-256
3f3a1e6b580d4d0c1d7d6a65cc90f8f7dd5109a7b79b8996db8dec215a07fb88. It rejects an unlinked passing receipt from
the same old generation, invalidates the accepted receipt after source changes, blocks gates after a current failed
recheck, rejects the preceding handover after reopening, and preserves earlier pass/failure records after repair.
The full current framework and workflow groups are being run before production application. P12-B016 remains open.

The final-source performance probe builds with SHA-256 8d68b123d2503edbf661b9d218e6e8fe2043ab3ad7b616ccfb60d46f2c7563ec.
Actual compiler argument records for generation, Llama, kernels and the CPU backend match the frozen historical arm;
the comparison record has SHA-256 1c72a44bd524c553b249fd45941f129787aa95f2ec0393e8c41915e3abe596e2. No timing
samples have been collected during active validation. This build remains bound to the earlier b733 production
snapshot; any accepted production repair requires a fresh final-source build and audit before measurement.

The focused manual-handover repair passes all 168 current framework cases and all 17 workflow cases before
production application. Their logs have SHA-256 6cf020b5447c20ccba02ba7e8f898c8155d9569a24c100c6e115ae1dd7e3f2ff
and 5b0196ebab29ac1bbd35c00b78eba3e23254b79fabc87062476eb402b35edc40. The applied owner strict build passes in
44.61 seconds, with log SHA-256 4abad6481d2cf73141cb7757818edbbba2a448abe48968f8101e7f8ce56a7bf9. The public
CLI/schema and execution-generation advancement remain unchanged; the README explains the accepted receipt's
source binding and retained history.

A fresh complete native run of the repaired source passes all 1,139 tests, with zero failed assertions or unexpected
errors. Its complete log has SHA-256 0c3a9d450a447b3bc3fb004eb5a49525337dafe62e0bcc112b1cb2252dc67c81.
Runner and harness remain unchanged before/after, with SHA-256
c1f3f9c2e6fa734166b7bded57504280b9df82e50fdc51a4689aa2e2623de273 and
3c3d919477320f554d561bdfbb4d54c359b0d35259a065cc4c87f27b9ece6de7. All 586 production source hashes match
the owner and the before-run binding d8d56200cee071a3595b64be536c4ebe360491ba24d150c39d947dfbea088fe1.
P12-B016 is repaired. This functional pass does not resolve quiet CPU timing or the aggregate release gate.

A fresh isolated coverage build now targets this repaired source with the same 586-source population, compiler
coverage flags and 90% requirement. Earlier b733 counters remain tied to their original source; their complete
numerical sweep is allowed to finish and cannot certify the repaired source. The repaired performance probe also
rebuilds, with SHA-256 ff7f13e132a489304449d5da5980341f416d1fbba246a8981efc17050c8ff9cd; its actual four
engine compiler argument records still match the historical comparison. No performance samples are collected
during competing validation. A no-op systemd probe successfully enforces the declared 4 GiB memory, zero-swap
and 180-second process envelope; this is environment validation, not a model measurement.

The repaired-source coverage root and test builds both pass. Their logs have SHA-256
82cf7ed9e81ac6606dd31ec476bb3db1f72cb77d1142eeba035fdaaca690d3cf and
eb59597b17569562479b644eac50424d803628d871ccbd658732ca947e068a9f. The isolated suite uses runner
616233602f2283572c56024539e5547275d00b946a71b5dd63ad5769549070d3 and harness
5917b6cf5be9a97cf9fa5c870fb12eddc1a99960515cd13031e7aa3a4a64bfcd. Its first launch failed before tests
because a disposable fixture directory was absent; that log is retained, the directory is created, and the complete
suite is running. No coverage percentage is claimed before reconciliation.

Two additional command regressions pass with all 19 workflow cases. They check reopened intent revisions and links
across all three registers, unchanged stored authority after refused commands, atomic configuration changes,
idempotency, preserved execution policy and accepted rulings over CONFIG. The complete workflow log has SHA-256
2d44564274e084df05dad474c485582dcca5e333bf051870a58c5c70485cac02. The owner strict build passes in 22.26 seconds,
with log SHA-256 3b4425f58ebcb4cd958ad0c40141ef1cbf9c77f29aca7e7f9b749f93cb48d9e1. Production source binding
remains d8d56200cee071a3595b64be536c4ebe360491ba24d150c39d947dfbea088fe1; the isolated coverage driver imports
those same frozen objects and adds only its own test units.

The matched benchmark audit detects that 18 dependency archives have changed since the original historical link.
That original executable is preserved. Both unchanged engine arms are now linked against the same 19 recorded
archives without forcing a library rebuild; archive hashes remain identical across both links. The common manifest
has SHA-256 668925813362bae9339df79a670508eaf7e450f99e4ca22119726ab626c171a8. The newly linked historical probe
has SHA-256 eeacd964eb8e0a7c01d32f930609450b25cae9dd3dd1f49068e4abe8bce4fc08; the candidate remains
ff7f13e132a489304449d5da5980341f416d1fbba246a8981efc17050c8ff9cd. Historical source matches its archive
(inventory SHA-256 6fa9ab4c3f996d2a1e1c49a3758daac0d8a56bcba0aec8333f93b7f36b20f6eb), both probe sources
match, and the four recorded engine compiler arguments still match. No performance samples have been collected;
the 28-run protocol, separate batch gates and host-load requirements remain unchanged.

The repaired-source instrumented suite completes with all 1,139 cases passing and zero unexpected errors or failed
assertions. Its log has SHA-256 ea7c0211487afbda9f89034c0f94dba655a065b7155b67ad405ecfd9a61dc62c. Production
and binary identities remain unchanged. The separate 19-case workflow run passes, followed by one additional
task-refusal case checking exact stored authority across invalid commands, blocking, cancellation and reconsideration.
That additional instrumented log has SHA-256 6a8aa8678d6cf25774fd41843c0b3e2ca85be66c4bf111f814dde2c719cebdc3.

Reconciliation retains all 586 eligible sources and reports 135,344/163,687 emitted lines, or 82.6846%. The 90%
requirement remains unmet. An explicit checked merge records empty PID directories without passing them to gcov-tool,
requires each merge destination to exist and checks that every admitted object file survives the merge. It reproduces
the initial reconciliation's exact line counts; no source or emitted line is removed. The checked summary and raw
gcov archive have SHA-256 4e1566598621ab5eeff23002d37f4994f223af586b8d9bbbe0a2f607c9b18585 and
27193d3ea4f8a0577786ef1b792efd01b7648801c9deabf26fa6f70a50f354ff. The initial empty-directory diagnostics
remain retained. Complete numerical conformance in this repaired-source campaign remains pending.

The earlier b733 sweep completes all 227,688 sequences and 6,056,520 logits with zero values outside tolerance,
unlearned outcomes or refusals. Its log has SHA-256 aae337fe3ab67dc5bee04bf76bb8e5f5ea6178c6d98089aa854dbf62a38a2e88.
Its separate completed reconciliation is 135,061/163,675 lines (82.5178%), with summary SHA-256
c8cc66ece58536d6e63c0d3b1f2388527bbc1307a567cb7c8363cfe93f2fd5eb. Historical test-object checksum diagnostics
are retained; no historical counter is admitted to the repaired-source campaign.

All 21 native workflow cases now pass, including document candidate revision, withdrawal, reintroduction, explicit
human rejection, approved document relocation and missing approved sources. The log has SHA-256
6e7b377bc5e30a63d1b22d3dd9b5c185c18202299b0c5c6b7395fe39c90a4b9d. The optional local Vulkan integer-product
test initially fails while constructing its deliberate NaN input under strict validity checking. A narrow test-only
block permits that fixture assignment; the device call and all existing refusal/output-preservation assertions keep
their checks. The complete native case then passes, log SHA-256
94011289d53f854933ea329112c62d168a3945908ad503e725ea77ccd757b044. No production code, gate or tolerance changes.
The owner strict build passes in 63.94 seconds, log SHA-256
7464b28dac895e9c1251edc5eb67a53c665c42fb7f75ab6e906f22307fc2e6d2.

Separate instrumented document-lifecycle and optional Vulkan cases also pass, with logs SHA-256
a4022b2160cbcc3991be7904677c40cb741195cd97ee9041a72e43367b445606 and
976b43b5cddda5d493c5905905ba708652f714a057b4ee119391a2159f215ea9. Every frozen production note remains
unchanged. These additional counters await the next reconciliation. The local Vulkan correctness test is not a
claim of production GPU performance. Quiet CPU timing, the frozen paired performance protocol and aggregate native
release receipts remain open.

Two strict nonfinite-input failures were found by enabling the existing real local Vulkan oracle cases. The first
raised a validity exception while iterating a nonfinite route share in `Backend.Device`; after that repair, the
second raised the same exception while reading a nonfinite vector element in `Platform.Device.Products.Run`.
Both guards now call the existing raw-array `Kernels.All_Finite` classifier before scalar reads. Output refusal,
resource release, arithmetic, public APIs and tolerances retain their existing contracts. No production validity,
bounds or range check was disabled.

Only deliberate invalid fixture construction uses narrow test-local validity suppression. The expanded mixture
regression checks quiet/signalling NaN and positive/negative infinity in every shifted route-share lane and every
source-input lane, with finite independent inputs for each case and unchanged sentinel outputs on refusal. All four
optional Vulkan oracle cases pass, log SHA-256 `91b063656440dad6f3982ed23b0949b9163c59e2f43c09047209570e040f60a6`.
All 67 native Inkling cases pass with the real local Vulkan path enabled, log SHA-256
`e6ca0433290e237a099b624f1e9113396d75fb985643ea3e3568d391da1d4fa7`.
The owner strict validation build passes in 168.12 seconds, log SHA-256
`e65eb9836fbc7ff82982216081de6ac89d28c3d3fca2f91a766e5b3fc06aeb28`.

The applied source hashes are `0e3888a093a893cc97569695971e5bd70e4e917ca98af3b2b302d9486958f0f8`
(`model_runner-backend-device.adb`) and `77101d2a113028e26a77a023d1ed61bd3aef5a501e6c95d8eb5bb30caaa5aa1d`
(`model_runner-platform-device-products-run.adb`). The existing CLI audit-operand repair remains intact. The fresh
586-source binding is `45e2bed38a448ca826a220dbd66928701fb2451efdd9f2a2ef4fa5d2e6159b17`.
A complete frozen current-source suite and a fresh isolated coverage build have started; no passing result is claimed
for them yet. The earlier 82.98% differential measurement is retained for its own source generation, rather than
retagged as coverage of these changed bodies. The coverage requirement and quiet-host timing/performance gates remain open.

The owner workflow group also now includes the validated permission-upper-bound regression. Its 25-case private
native run passes, log SHA-256 `8397a49775fb7675454d5d16b349f9c92c39845d7afefaf104338f5bfae54203`.
The separate instrumented permission-boundary case passes 1/1 in 3.08 seconds in a new test-driver namespace.
Those counters and the previously passed repository/init/Git/Vulkan counters await reconciliation; no new percentage
is inferred from individual passing tests.

The first complete suite for source binding `45e2...` stalls: its parent consumes no additional CPU for more than ten
minutes while three fake MCP helper trees remain alive. The owned suite and its own helpers are stopped after the
process tree is retained in `/tmp/phase12-native-latest.n1fqGx/stalled-suite-termination.json`; unrelated jobs are left
untouched. This is a failed/incomplete run, not a passing full suite or quiet timing result. Attaching a debugger is
refused by the host's ptrace policy. In a separate fixture directory, the same command/hooks case passes alone under
a parent debugger in 29.60 seconds; a complete reproduction under that debugger is now running to expose the
interaction. The existing strict build and 67-case device/numerical result do not establish an aggregate suite pass.

Fresh current-source coverage root and harness builds both pass, logs SHA-256
`8eb62d6ac68a03e2a251941a5e063f576150e91ef5b656cc80690b4ad2cb4e57` and
`eb59597b17569562479b644eac50424d803628d871ccbd658732ca947e068a9f`. Its instrumented native Inkling/Vulkan group
is running in a separate execution copy; no current-source percentage is claimed before reconciliation.

The paired-performance candidate is refreshed from the actual current bodies and inlining caller. Its binary has
SHA-256 `698d36c520700f6b7f33a5bc021d90c088332875d396b8bde042836d5145ec1d`. All 19 common dependency archives remain
unchanged before/after compilation and bind/link. The four recorded engine compiler-argument lists still match the
historical arm exactly (receipt SHA-256 `1c72a44bd524c553b249fd45941f129787aa95f2ec0393e8c41915e3abe596e2`). A new
launcher binds this candidate to all 586 current sources; only its source/binary identity pins change. The frozen
28-run design, per-batch 1.05 gates, model/prompt identities, resource envelope and quiet-host guard remain intact.
No performance sample is admitted during the active tests, builds or other host work.

The completed prior-source counter reconciliation includes the passed repository views, initialization, Git status,
GSQ products/input-cache/experts and permission-boundary cases. Its repaired-only result is 135,798/163,687 lines
(82.9620%), summary SHA-256 `2b3e6a4e8299a043a3cda73b45244bb661cb4d6b28e51f6d9a8997da9b971736`.
The differential union checks actual emitted-line identities as well as file SHA-256 equality for every retained
unchanged file. It covers 136,092/163,687 lines (83.1416%), summary SHA-256
`bf84d8be864a81b4064528c0ff9391cc2590c60b84fbb85d02d8281bd6dee92b`. All 586 sources remain included. The
pre-change CLI source retained alongside its original ALI/object/notes is verified against the prior manifest;
all frozen production notes remain unchanged. This receipt belongs to d8 and does not qualify the later three
changed CLI/device bodies or meet the unchanged 90% requirement.

A further public-command regression checks mixed batch component reassignment: candidate and accepted movable
work change home without approval changes; rejected work, requirement-owned work and a checked active workspace
stay intact. Both task revisions journal two events in one transaction. Other allocators, configuration, authored
intent, results and invocation/verification/workspace records remain exact; no-op/refused commands leave authored
authority unchanged. Rebuildable indexes and event-consumer cursors may refresh from preceding work, as their public
contract allows. Initial fixture mistakes in confirmation, component-qualified IDs and derivation ordering remain
recorded separately. The complete 26-case native workflow group passes, log SHA-256
`cbe4bd381d8f6c6c61abc6b9181740abc3eecb4230f9aff22dfadebaeb99cdc5`; its new test body has SHA-256
`d1da6430327730cbcf5a575460aa33631bdf49bfc8191db2ced4a47f54d7ba83`. The case is applied to the owner; owner test
validation is running. Production source binding remains `45e2...`.

The current standard complete suite passes 1,149/1,149 with zero failed assertions or unexpected errors and exit 0.
Its log has SHA-256 `3066b466198850fe9f065b440b764ae85897ce0427bf2d4468000d3ae1803d2b`. All 586 production source
hashes remain at `45e2...` before/after, and both frozen executable hashes remain exact. The runner is
`a2a264baf2532eb36e4a267b6cacaea29f3e0a38178e87efc3744f47baee05c1`; the current 26-workflow harness is
`0f32b8ca909a8bebbd5cfaa647a01a707aea590217453f0f920d188a2753236e`. This functional run overlaps instrumented
and debugger work; its 293.75 user plus 65.75 system CPU-seconds are diagnostic and do not qualify the unchanged
140-second quiet-host bound. The owner test validation also passes in 25.59 seconds, log SHA-256
`50c3ae532a3457e008182137b845f0df3e01aa1af11fda8741ae7e4c4b0257a9`.

The Vulkan-enabled complete debugger reproduction finishes with the MCP case passing. It reports 1,147/1,148,
with its sole error caused by the temporary reproduction lacking the root build-metadata directory required by the
stack-frame test. The complete log, including this setup error, has SHA-256
`b9171e17de1aa82eecc043b7be4216a05aad9629b320f7d7e2eab47fa6a3f4aa`. The earlier stalled run remains retained;
this debugger control does not explain that intermittent failure or turn its terminated run into a pass.

The current-source instrumented native Inkling group passes all 67 cases, including actual Vulkan oracle paths,
log SHA-256 `a66a55ad86a92f9bdb33c122e8bbd79089907d4813004607c0556cecfcd47323`. All 25 cases in its frozen workflow
harness pass, log SHA-256 `842b0132247e3b39231cd790faa703df679ced3135912701c533ebcde61bfb5f`; the separately added
26th case also passes 1/1. The existing product equivalence and quantized integer-walk cases pass under instrumentation.
Their test counters confirm actual device entry and computation, including one skipped software entry and one opened
nonsoftware entry, rather than an empty inventory pass. These are correctness results, without a GPU performance claim.
The first partial current counter receipt includes all 163,690 eligible emitted lines; the additional workflow/device
counters and full CLI group await reconciliation. No aggregate current-source coverage pass is claimed.

The new task-inspection regression exposes an explicit-profile bug: `/task context TASK-001 profile=absent`
incorrectly creates a context using the default model profile. Parsed `NAME=VALUE` settings are stored separately
from positional operands, but `Show_Context.Profile_Typed` reads only the positional suffix. The isolated repair
uses the existing typed input before the legacy direct-request suffix and rejects unsupported or empty context
settings. Its strengthened positive check requires the explicitly configured profile's 2,300-token budget;
unknown, empty and unsupported settings must refuse without creating another manifest or changing task/evidence
standing. Early lifecycle checks pass after the isolated fix; the complete lifecycle remains under validation.
Owner source stays at `45e2...` until the focused repair is accepted. No old measurement is relabelled for this body.

The copied current production tree has exactly one source difference from the owner, the task body. Its source
manifest has SHA-256 `956ca60d3be5c67535d65d482494a448f541822fa738411ba1f14c0f59fddfa2`; the private task body has
SHA-256 `4f25091ee28206a8ba983be973e814bc2adf1715c436d57a090d28c7fa33f372`. The native compilation passes.
The first later fixture failure was an over-specific assertion that every audit printout repeats the task ID;
a blocked task validly prints its definition revision and history without that ID. The fixture now checks the
actual audit header and retains all primary-record, source, invocation and verification preservation assertions.

Shared host admission is documented in `/tmp/phase12-shared-host-validation-contract.md`: builds/tests/audits and
source changes take a shared `/tmp/phase12-baseline-host.lock`; quiet admission plus a complete frozen timing run
requires exclusive ownership. `/tmp/phase12-with-host-lock.pl` wraps an argument vector in that cooperative lock.
Existing launchers must be invoked through it; the quiet-host guard, resources, sample design and gates stay unchanged.

The new inspection lifecycle case passes against exact production binding `956ca6...` in the isolated native harness.
It checks primary-record, source-byte and invocation preservation across candidate, dependency-blocked, operator-blocked,
accepted, workspace-verified, integrated, stale-source, explicitly failed verification, reopened, rejected/reconsidered,
cancelled and parent/child states. A configured small profile must use its own 2,300-token budget; absent/empty/unknown
settings and extra operands refuse without new manifests. An explicitly started second attempt makes the earlier receipt
`Stale_Generation`; reopening itself performs no agent call. Cancelling a parent leaves each child's approval intact,
consistent with the existing CLI contract. Historical passing and failed records remain byte-identical.
The private all-27 run passes this new case in 29.256356 seconds, while two existing subprocess cases fail to launch
because this custom directory has neither `../bin/model_runner` nor `bin/tests`. That run is retained as 25/27, not
represented as a complete pass. Only the new child and registration were applied to the owner; existing concurrent
refusal and permission expansions were preserved. The owner's normal strict test harness is now building, after which
its ordinary working-directory layout supplies both required executables for the all-27 check.

The normal owner strict validation build passes in 53.82 seconds; its log SHA-256 is
`85a541afc7bcfe0bac06b336e8075e26e58814da10b0ab6a8de16ec26a121111`. The complete workflow group passes **27/27**,
with zero failed assertions or unexpected errors, using the normal native subprocess layout; log SHA-256
`5c56644d21e0533ada25a4a193e4c505c360a9b158409784c1c2f878f00c43ca`. The new inspection case passes in 6.240847
seconds. Its body SHA-256 is `7656ea83baad304c2192b05eb379bb55655ec83cbb28048d91a5237ae48e632c`.
The resulting native runner and test harness SHA-256 values are respectively
`dd1d271e895fe6db5c6b71209e9106f2a9f917960c0dc2817851ca57210fa816` and
`904e9b2300670f5635fdb4dfae539c39c37425abdedc41c3405c0ecc82e00919`.
All 586 current production hashes still match binding `956ca60d3be5c67535d65d482494a448f541822fa738411ba1f14c0f59fddfa2`.
The earlier private-directory 25/27 run remains failed and separate. No aggregate coverage or timing pass follows from
this focused workflow result. A new isolated namespace instruments only the changed CLI task handler, leaving every
older source, binary, coverage note and counter tree intact.

A separate per-case CPU diagnostic uses the unchanged owner production objects at binding `956ca6...` and exactly
the normal `Ready_For_The_Suite` setup. AUnit visits the filter twice per case; summing its successive CPU deltas
retains both visits and gives one CPU total per case. It uses the unchanged gate's `Host_Load.Processor_Seconds`
reader (this process and Ada tasks, excluding subprocess CPU). All 67 native Inkling cases pass. Their combined
parent/task cost is 119.07 CPU-seconds under concurrent host activity. Three cases account for 103.51 seconds:
earlier prefix fallback / sixteen-query Q4T tiling 36.27; checkpoint restoration past a slid window 35.98; timed
DSpark policy 31.26. The remaining 64 use 15.56 CPU-seconds. This is diagnostic evidence, not a quiet qualification,
matched performance result or approved optimization. Its summary is
`/tmp/phase12-cpu-case-profile/inkling-cpu-summary.json`, SHA-256
`cc716a00de32505f8068835f905dcfe47e3af820d36608c99cda7f92acc0765a`.
The older private Sequential_Dot experiment remains unapplied. Its older baseline and candidate trees now differ in
five production bodies, so their preexisting binaries are not a clean one-change A/B for the current source. A fresh
stack sample of the costly prefix case is being taken before choosing any production change. Workloads, gates,
thread counts and numerical oracles are not shortened or relaxed.

CPU hotspot sampling of the costly prefix case passes its unchanged numerical oracle with 6,622 recorded samples
and zero lost samples. Self samples concentrate in the quantized reference tile (30.68%), attention accumulation
(8.88%), convolution (8.16%) and worker dispatch/waiting. Reports and raw data are retained under
`/tmp/phase12-cpu-case-profile/earlier-prefix-perf*`; restricted kernel symbols remain unresolved. These are diagnostic
samples, without a quiet timing or performance qualification claim.

A private compiler-isolation trial keeps the existing fold arithmetic and checks but adds `No_Inline (Fold)`.
All four interleaved diagnostic executions pass the same prefix oracle. Baseline CPU totals are 24.18 and 23.09
seconds; candidate totals are 47.16 and 25.17, with documented concurrent-host variation. No reliable benefit is
established, so the trial remains unapplied. Its retained result is
`/tmp/phase12-fold-isolation-trial/diagnostic-result.json`. The next isolated trial hoists repeated output-vector
index calculation out of the row loop; arithmetic operations, range checks and validity checks are retained.
The owner production source remains binding `956ca6...`; neither trial supplies release evidence.

The shared task-display repair is now strictly built and source-bound: all 586 production sources match manifest
`f5f49bb6010fb1fc150501ba73f4141aec251bf7f4204abf877f3cf4e781b0aa`; the changed task body is
`56d5b596e3687b317071a9ac9012700bac9be78d5d085b475a1cb10742e335bf`. The normal owner validation build passes in
75.33 seconds, log SHA-256 `5e08bbadc251a73dbf74b175b957780f55361b3d0a82065701f1db5db587e8d1`.
All 27 native workflow cases then pass with zero failed assertions or unexpected errors, log SHA-256
`3d601b3d5c05800d1b0a46612b857e387f316484f2803a2e07fc290c6ba53c10`.
The frozen source, native runner and harness are retained under `/tmp/phase12-native-latest.k49pyK`; their executable
SHA-256 values are `4ef54ff1a42adec551965af9ab13ea4b6eaf116e4480fc21574113b6f7ab2d29` and
`c586ce5aba7a6f46e0b8bf44824452d9dcfb44482869e9d0cdd7d64a4cb8cb1d`. The final source recheck matches the snapshot.
Earlier `956ca6...` focused receipts and `45e2...` aggregate results retain their original identities.

The inference probes and 19 dependency archives remain unchanged because these CLI display changes are outside the
probe's linked closure. A new performance launcher changes only the full source manifest, its digest and frozen source
root to the validated `f5f49...` snapshot; the workload, binary identities, 28 samples, both batches, resource bounds,
output digest and 1.05 ratio gates remain unchanged. Immediate admission again refused concurrent Qwen/compiler jobs
without starting a sample. A bounded passive monitor now waits for ten quiet five-second snapshots under the exclusive
host lock, releases admission when competing work appears, and launches one campaign only. A campaign failure ends the
monitor without retrying samples. It observes for at most 1,800 seconds; no quiet or performance pass is claimed yet.

The genuine 8B native-work proof is refreshed for frozen source `f5f49...` and runner
`4ef54ff1a42adec551965af9ab13ea4b6eaf116e4480fc21574113b6f7ab2d29`. In a new private project, Qwen3-8B-Q4_K_M
produces 71 tokens in 130 recorded seconds and makes one actual `edit_file` call, changing only the explicitly
permitted subtraction expression to addition. The protected oracle first fails after strict compilation; following
model work it is independently rebuilt from scratch and passes 1,089 addition pairs, both boundary identities and
both overflow rejections. Native `VER-000001` passes, remains current, and all four completion gates pass.

All nine protected inputs, including the oracle, interface, toolchain lock, runner, source manifest and actual model
bytes, retain their exact hashes. Exact request replay returns a byte-identical outcome with one invocation total;
the public invocation and verification records remain byte-identical. Changing the timeout under that operation ID
is refused as `MR-FRAMEWORK-0012` with native exit 6. Alire maps this nonzero child status to its own exit 1; both the
wrapped observation and direct native confirmation are retained. The complete proof report is
`/tmp/phase12-native-model-proof-current.fameja76/report.json`, SHA-256
`ab362735f63b13033a6a0881de5544aa7eed3a97a9cb76959c4ac0091e7e9d5e`. It remains an explicit bounded passage-edit
proof, not a general coding-quality claim or aggregate release receipt. All earlier proof attempts remain retained.

The single passive performance admission did find 45 sustained quiet seconds, then its unchanged campaign completed
12/28 samples before an unrelated compiler invalidated the window. The failed receipt is retained at
`/tmp/phase12-passive-task-show-perf.bWJOjM/campaign/failed.json`; elapsed time was 72.147 seconds. Its process ancestry
places the competing compiler under another session, while this session's shared-lock work waited. No partial ratio,
performance pass or sample retry is claimed. The monitor has exited and is no longer reserving the host.

A separate adapter-only coverage run preserves frozen source f5f49 and instruments only CLI.Work and
CLI.Headless_Work; inference remains at its original native optimization. The genuine 8B passage edit succeeds
with one invocation and edit, 71 generated tokens and 121 recorded seconds. Forced independent arithmetic
verification, all four current native gates, nine protected inputs, exact replay and conflict refusal pass.
Every executable, object and coverage-note identity remains unchanged across execution.

The complete emitted-line inventories are retained: CLI.Work covers 195/1,548 lines and CLI.Headless_Work
333/571. Compared with the retained source-identical 45e union, this contributes 23 and four new lines.
The partial receipt /tmp/phase12-work-adapter-coverage/adapter-evidence/summary.json has SHA-256
9e303a7aa1360a9ae2040e5522d8b6678cb9320889ae5be6a9122992ba73a8a9; validation summary SHA-256 is
2ec9f2c3daa93f087067d3447aaa2e8c450649ecd8caf33ecf81fda2c9abfd61. No aggregate percentage or 90% pass is inferred.

An additional private workflow oracle passes for explicitly refused agent proposals, both verified workspace
work and blocked work. It preserves configuration permissions, existing candidate approval, task counts,
project source and exactly one agent call. Operator guidance names distinct proposed tasks and avoids offering
an existing candidate again. The first fixture used inherited default grants, which legitimately allowed
candidate proposals; the passing version explicitly sets propose_tasks and create_children to off at both
project and kind levels. Production permission defaults are unchanged. The successful log SHA-256 is
522dd4e57ba01ea6b035074c5947269fdeb7795ee4b9fb8eb903854e6f4906af. Owner integration and coverage remain pending.

The additional proposal-refusal oracle is integrated as the 28th owner workflow case. The unchanged strict
validation build passes in 103.84 seconds, log SHA-256
41c852418a474089a0033a037991a9a7e3213776b4d8b4a3448f794acbe10d42.
All 28 workflow cases pass, with zero failed assertions or unexpected errors; log SHA-256
3be2a0e68189917457ad6d05896873538729c38d25f290c8f0beffe1d10211a3.
The new child has SHA-256 914308da857cd31454a1e0e319499986d2fe44097183a0a8835d2f02739d385a.
Existing concurrent test expansions are preserved. All 586 production source hashes still match f5f49;
production behavior and permission defaults are unchanged.

The additive partial coverage receipt is
/tmp/phase12-work-adapter-coverage/adapter-plus-proposal-evidence/summary.json, SHA-256
5ef0970339728c8b51902cd47878c6af9042c94d4404e0aaac1cdd9642967613.
It retains all 1,548 emitted CLI.Work lines and covers 555; CLI.Headless_Work remains 333/571.
Compared with the retained source-identical 45e union, combined new coverage is 130 CLI.Work lines and four
headless lines, including the earlier real-model contribution. This is 107 additional lines from the proposal
oracle; it is not an aggregate coverage pass. The original source-bound receipts remain unchanged.
