# Phase 12 production assessment implementation plan

**Status** Partially implemented. This extends the [incremental repair verifier](phase12-incremental-verification-plan.md).
The full gate retains release authority.

## Implemented behavior

The confined repair adapter compares the inputs selected by its staging
rules, including test registrations, tools, fixtures and project files.
For changes confined to unambiguous Ada bodies under `src/`, it compiles
the edited units together first. A compiler error identifying one of those
bodies ends the attempt. Mixed changes, duplicate names, subunits and
inconclusive probes fall back to the normal build. The adapter follows local Alire pins, lock links and
GPR imports across the five enrolled projects. It compares old and new GNAT
ALI and binder edges for observation. Missing records expand the scope.
No observed subset authorizes publication. Set `PHASE12_PRODUCTION_MODE=full-v1`
in the adapter environment to run the original build directly.

Live execution, the supervisor's second inspection and qualification ask
Improve for the enrolled project's status. The coordinator requires exactly
one matching project in the response. A work item whose project number
disagrees with its enrolled root fails before dispatch. Existing non-live
execution requests keep their portfolio fingerprint.

The planner compares the backlog's assessed source with the working tree before calling Improve. On a mismatch
it checks pending work under the coordinator lock and defers discovery
only if no campaign still needs inspection. A match still
requires deployment inspection and a fresh selection under the coordinator
lock. Pending verification, recovery and incomplete fingerprints follow the existing checks.

On 28 December 2026 the five serial repair planners took 937 seconds
from 17:43:41 to 17:59:18 CET to defer on stale sources. The first cycle
with the early check took 18 seconds from 18:16:56 to 18:17:14 CET for
the same five decisions. These are service journal intervals from one pair
of runs. They measure planner deferral only. They do not establish repair
latency or certify any cached result.

Ada Quality binds the analysis mode to its assessment profile. Each worker
retains at most 8,192 clean file results keyed by relative path, contents
and policy. It samples every sixteenth hit. A mismatch clears and disables
the cache in that worker and repeats the scan. Use
`ADA_QUALITY_ANALYSIS_MODE=full-v1` for fresh scans. Candidate failures leave
explicit blocked indicators for unrun dependent checks.

Model Runner derives `--plan` and execution from the same checklist.
`--assessment` uses the full acceptance profile. Ada Quality checks its ordered
receipts and rejects incomplete output. `--short` and `--only` yield feedback.
Unfiltered releases always execute the full checklist including long fuzzing.
Each host conformance group covers one architecture and format across both
backends and applicable shapes. Each child must return the expected group
names in order and one accounted report. The focused command provides host
feedback only. The parent checks ordered tiled and mixture device groups
and reconciles their sequence counts separately. An optional sweep can run
entirely on the host. A partial device inventory always fails. Unfiltered
release checks require device conformance and device execution in both
container fuzz campaigns.

The isolated binary32 run on 28 December 2026 reconciled 32 parts,
8,688 sequences, 883 device sequences and 111,272 logits. Seed 1 exercised
2,000 container cases including 406 on the device and 8,000 text cases.
The worker report carries durations as fixed-point values. The test probe
includes nanosecond values that were truncated by floating-point conversion.
The full all-format release remains a separate check.

The AUnit mutation regression in `tests/src/tests-gguf_cases.adb` keeps seed 1
case 275 and seed 1200 case 793. The gate runs its short container and text
campaigns before conformance. The separate long campaign remains fresh and
uses seed 1 with 2,000 container cases. Its step fingerprint covers the test
executable, checker, working directory, profile and arguments.

Run the following separately from the repository root. Each invocation uses
a disposable workspace including uncommitted inputs.

```sh
tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" cache'
tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" cache-miss'
tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" summary-clean'
tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" summary-cache'
tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" feedback'
tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" observer'
tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" audit'
tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" analysis'
tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" runner'
PHASE12_RENDER_DEVICE=/dev/dri/renderD128 tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_production_assessment.sh" device'
```

The `cache` target builds AUnit 26 with GNAT 15.2.1 and runs a consumer of
Ada Quality Summary's counting rules. It verifies the cached objects and
ALI files against that fresh build, assembles a private archive and requires
the second consumer to match the first executable and output byte for byte.
The warm timing includes lookup, input hashing, validation, archive creation
and rebuilding and running the consumer. It excludes producing the fresh
reference, which is still required on every invocation.
On 2026-12-28 one isolated comparison verified 46 files and measured
4.085 seconds cold and 1.003 seconds warm.

The `cache-miss` target ignores shared builds and exercises the clean path.
On a miss both targets use a private fixture for the remaining checks.
They change a source while preserving its timestamp, change the requested
profile, compile with O1 instead of O2, simulate interrupted publication
and reject missing, linked and corrupted files. Only the disposable
workspace receives writes.

The `summary-clean` and `summary-cache` targets run the instrumented Ada
Quality Summary suite and the snapshot tests. Compare their coverage counts,
source and toolchain fingerprints and per-file evidence. Independent gcov
compilations embed different timestamps. The cache test checks executable
identity by keeping the consumer and binder objects fixed, rebuilding AUnit
from source and running just the linker again.

The `feedback` target compares the checkout to HEAD. It selects four focused
tests for isolated changes to the CLI chooser body. Changes to a single
fuzz harness run the corresponding campaign. Container feedback also runs
the historical mutation regression. A change to a Mamba, Mamba2 or RWKV6
batch implementation selects the corresponding host cases across all 28
formats and both arithmetic modes. Mamba changes also exercise Jamba.
Unknown changes, shared code, missing metadata and invalid inventories fall
back to the full host checklist and long campaign. The build-only adapter
does not execute candidate tests. These commands produce feedback only.

The `audit` target tests repository defaults. These defaults may differ
from a live installation. The one-time `enrolled` target reproduces the
existing local deployment only when the original three executables, unit
references, installation inputs and embedded digests match
`preserve_enrollment.py`. It changes only staged source copies. It refuses
an unknown or already migrated installation. Neither test target installs
files, issues grants or changes the live configuration.

Scheduled Ada Quality Summary coverage may reuse only the native AUnit
Install objects whose input fingerprint and entire member manifest match
the clean comparison. The profile pins the collector, which pins the helper.
The helper stages verified copies in private scratch and lets GPRbuild
check dependencies and construct its own archive. A miss restores clean
sources. Changing the helper requires a new collector pin after comparison.
On 28 December 2026 both builds covered 3,373 of 3,491 lines, with matching
per-file evidence. All 46 AUnit members and both relinked executables matched.

Cross-run reuse of case reports and discovery campaigns still requires
independent comparisons. A downstream project requires a trusted
consumer observation under the existing portfolio policy. The repair adapter
cannot supply that observation.

**Target outcome** The scheduled cycle determines what a repair can affect, obtains
current evidence for each required check and resolves the original finding.
It does so without an operator selecting checks, clearing caches or restarting
jobs. Measure success by elapsed time to verified resolution, including failed
attempts, compilation, cache validation and recovery.

## Starting point before these changes

- Model Runner's `tools/src/check_all.adb` uses separate stamps for the
  full check, short check and long fuzz campaign. They share a broad input
  fingerprint. The stamps live under `obj/gate-stamps` in the build tree.
- `tests/src/tests_main.adb` groups the suite, repository checks, conformance
  and fuzzing. A recorded failure can still be followed by expensive checks.
  The existing short sweep omits weight formats the release must exercise.
- `tests/src/conformance-parts.adb` derives the partition count from worker
  capacity and architecture count. `tests/src/conformance.adb` distributes
  cases across those partitions. The observed 32 parts are a scheduling
  choice. A part number cannot identify reusable evidence.
- Ada Quality already exposes assessment reuse in its check plan. Establish
  which checks actually run for each enrolled profile before changing
  invalidation. Improve's coverage verifier already handles some independent
  test executables. Preserve the existing ownership of those decisions.
- During Summary qualification two successful primary runs differed by two
  covered records. With identical primary counters, reconstructed and full
  reports matched byte for byte. Compare optimizations against the same
  inputs, isolate variable results and record them explicitly.

## Delivery order

### 1. Record costs and separate repair checks from release checks

**Owners** Quality Manager, Ada Quality and Model Runner.

1. Trace the scheduled path from `qm_automatic_assessment.adb` through Ada
   Quality's check plan and release checker to `check_all` and `tests check`.
   Inventory checks that execute twice for the same candidate and profile.
2. Give each check a stable name, owner, prerequisites, evidence format,
   mandatory profiles and failure behavior. Keep the definition in the owning
   runner. Have the coordinator consume the versioned plan and verify the
   resulting receipts. Avoid a second checklist in the scheduler.
3. Distinguish preliminary repair feedback, independent acceptance and
   release qualification. Early feedback can use a focused case or short
   sweep. Acceptance must account for every policy requirement. Releases
   retain fresh full validation, all formats, mandatory device and confinement
   checks, long fuzzing and checklist self-tests.
4. Record queue delay, wall and CPU time, staged bytes, peak scratch use,
   cache lookup cost, checks executed or reused, and reasons for expansion.
   Report these through the existing journal and progress timer.

**Exit test** A repair receipt cannot satisfy a release request. A cold run
accounts for every existing check, including failures and skipped steps.
An unsupported profile selects the existing full path.

### 2. Stop failed repairs early

**Owners** Model Runner and Improve. This can ship before evidence reuse.

Run scope and source checks, the affected compilation unit, the original
failure reproducer and inexpensive mandatory checks before costly suites.
When a required check definitively fails, stop dispatching dependent work,
collect diagnostics and close child processes. Record the failed check,
its inputs and all unrun checks. Preserve cleanup and independent diagnostic
checks required by policy. Feed the failure to the existing repair planner.

Separate a failing candidate from stale inputs, tool failure, exhausted
resources and missing hardware. Route infrastructure failures through
[autonomous recovery](phase12-autonomous-recovery-plan.md). Resume at the
first unverified step after recovery. Keep one quality job active at a time
and process outstanding findings before new discovery.

**Exit test** Inject a compiler failure, failing assertion and repository
violation separately. Each prevents the expensive sweep and long fuzzing.
A killed worker leaves no pass receipt, abandoned child or scratch tree.
An unchanged rejected candidate does not repeatedly consume the cycle.

### 3. Bind evidence to individual checks and calculate impact

**Owners** Project Tools for shared fingerprinting, each runner for its input
inventory, Ada Quality for measurement provenance and Quality Manager for
coordination.

Build a versioned dependency graph from Alire manifests and locks, GPR
projects, GNAT ALI and binder records, test registrations, generators,
foreign libraries, subprocesses and declared runtime inputs. Resolve reverse
dependencies across enrolled projects. Compare both old and new graphs for
renames, deletions and changed registrations. Expand mixed changes by union.
Missing metadata, unresolved dispatch, untracked resources or conflicting
graphs require complete checks for the affected scope.

For each check hash a canonical length-framed inventory of the applicable
inputs. Include tool and checker identities, build switches, platform,
policy, fixture versions and any relevant device or runtime settings.
Record the full candidate identity separately. An independently validated
receipt must prove which earlier result applies to which current inputs.
Recheck those bindings before publication. Keep failed or incomplete results
out of the reusable pass store.

| Change | First work | Required expansion |
|---|---|---|
| Documentation | Examples, links and generated documentation | Follow generators, runtime resources and embedded examples |
| One test body | Affected runner and regression case | Include shared state, fixtures and registration dependencies |
| Production body | Compile unit, local analysis and consuming tests | Include inlining, generic instantiations and indirect effects |
| Public spec or shared library | Reverse dependency closure across projects | Rebuild and reanalyse every affected consumer |
| Parser or input validation | Regression corpus and parser checks | Include downstream decoding, long fuzzing and affected fixtures |
| Numeric kernel or format | Applicable conformance cases | Include every consumer of shared arithmetic and dispatch |
| Toolchain, policy or configuration | All checks consuming that setting | Global or uncertain effects invalidate all affected evidence |

**Exit test** Change one input at a time, remove a graph edge, rename a unit,
alter compiler flags and change a dependency during verification. Every
affected check must run or safely expand. An unrelated edit must preserve
the eligibility of independently proven results.

### 4. Narrow static analysis and assessment

**Owner** Ada Quality. Extend its existing planner, reporting and storage APIs.

Classify each rule as file-local, dependency-sensitive or project-wide.
Recompute local facts for altered files, invalidate consumers for semantic
changes and rerun global checks when their input sets change. Recompute
project totals and thresholds from a complete inventory. Remove deleted
units and preserve finding identities, suppression history and baseline
provenance. Confirm the original finding is resolved and check for regressions
before declaring success. Other tools consume the owner's reporting API.

**Exit test** Compare full and incremental findings by identity, severity,
location, suppression, status and totals. Exercise new and removed files,
shared declarations, changed thresholds, identical counts with different
findings and a genuinely empty result.

### 5. Reuse trusted dependency builds and fixtures

**Owners** Model Runner and the project that produces each artifact.

- Start with one expensive unchanged dependency in a small enrolled project.
  Bind the artifact to source and transitive dependencies, compiler and ABI,
  flags, generated configuration, paths, build profile and instrumentation.
  Verify that a clean consumer build links and behaves identically.
- Separate trusted artifact production from candidate execution. Use
  read-only, digest-checked artifacts. Keep candidate objects, raw counters,
  temporary databases and mutable test state private to one run. Reject
  incompatible or non-relocatable artifacts and build locally on a miss.
- Give each deterministic fixture its own key covering generator, data,
  seed, architecture, shape, format and schema. Verify bytes on reuse.
  Recompute independent reference outputs when their implementation or
  inputs change. Regenerate mutable and explicitly fresh fixtures.
- Keep Phase 12 work inside `tools/phase12-run` and its disposable 6 GiB
  scratch space. Use the existing authorized read-only cache where suitable.
  If a new persistent store is needed, implement its trusted publisher,
  quota, atomic writes, eviction and cleanup before enabling it. Preserve
  the clean build path when unavailable.

**Exit test** Compare cold and warm runs, change one transitive library,
switch optimization levels, corrupt an artifact and interrupt publication.
Verify that stale artifacts cannot load, writes cannot escape the scratch
workspace and total time including validation decreases.

### 6. Select conformance cases and narrow fuzzing

**Owner** Model Runner. Build on the existing conformance and fuzz runners.

Enumerate the complete expected conformance inventory before partitioning.
Identify a case by architecture, operation, weight format, shape, backend,
fixture, and applicable reference and tolerance versions. Select cases
through the dependency graph, then distribute the selected cases to workers.
Reconcile results by case identity. Detect missing, duplicate, skipped and
failed cases. Keep device evidence separate from CPU evidence. Changes to
shared math or the independent reference expand to all affected cases.

For fuzzing, separate fixed regression inputs from discovery campaigns.
Track parser, harness, mutator, corpus, seed, case count and runtime policy.
Always replay relevant historical failures. Reuse deterministic campaign
evidence only when policy permits and all inputs match. A requirement for
fresh discovery always runs. Preserve the release campaign of 2,000 cases.

**Exit test** Repeat with different worker counts and partition boundaries.
The same case inventory must produce the same verdict. Inject a defect
specific to one format, a shared-kernel defect and a parser failure.
Require detection in all three trials. An unrelated UI edit should leave
eligible numeric and parser evidence intact.

### 7. Qualify, deploy and recover automatically

**Owner** Quality Manager with independent evidence from each check owner.

1. Start with a small enrolled project and existing repair work or isolated
   fixtures. Calculate scope in observation mode while the full result
   remains authoritative. Run comparisons serially. Include passing,
   failing, no-gain, interrupted, cold-cache and warm-cache cases.
2. Compare exact results and decisions. For variable checks use paired
   comparisons with identical inputs and counters. Keep unstable checks
   fresh until their behavior is understood. Measure median and 95th
   percentile resolution time, sample size, hit rate and storage cost.
3. Promote each project, check and change class independently through the
   existing qualification process. Require no missed failures, no unexplained
   differences, complete evidence and measured end-to-end benefit. Roll out
   across Ada Quality, Ada Quality Summary, Improve, Quality Manager and
   Model Runner as each qualifies.
4. Sample enabled scopes against clean runs within the scheduled cycle.
   On disagreement, suspend reuse for that scope, invalidate derived
   evidence, reopen affected work and remeasure before publication.
   Retain prior reports and diagnostics. Requalify after correction.
   Provide a versioned full-only setting and test rollback after restart.

**Completion test** Starting only from the timer, demonstrate a local
repair, a shared dependency change, an unrelated documentation edit, a
failed candidate and a damaged cache. Verify correct scope, cleanup,
automatic recovery, resolution of the original findings and a fresh full
release check. Publish the timing and equivalence results for each enrolled
project, including the checks that still require full execution.

## First implementation milestone

Deliver stages 1 and 2 with scope decisions from stage 3 logged in observation
mode. Demonstrate that a deliberately failing repair stops before conformance
and fuzzing, a passing repair receives the current full verdict, and a release
still executes the entire checklist. Use those timings to prioritize the
remaining implementation work.
