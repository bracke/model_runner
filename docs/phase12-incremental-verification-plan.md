# Phase 12 incremental verification plan

**Status** The repair collector now supports staged verification and qualification
of separately linked executables. The existing full verifier remains authoritative
during qualification. Results belong to the exact enrolled inputs and expire
when the dependency closure changes.

## What runs automatically

Improve builds its Ada repair collector as
`tools/groups/bin/verify_model_coverage`. The service runs its pinned installation. The independently pinned assessment collector
stays available for complete measurements. `tools/phase12/bin/phase12_status` reports
timings and scope decisions from the service journal. Durations are in
milliseconds. Scratch usage is sampled once per second.

The smallest reusable group is a separate executable. The verifier retains
the whole AUnit process for shared setup, ordering and registration. For
Ada Quality Summary and Improve, Improve’s `tools/groups/bin/coverage_groups` checks GNAT
binder order and compiler dependency records before separating snapshot and
CLI checks from a changed test. Qualification compares the union of line
identities against the full run, then checks the counts against the owner
report. The coordinator's `qm_coverage_groups` checker independently counts
the union from the primary and auxiliary masks before publication.

The first matching candidate runs the full checks. A slower or inconsistent
partition stays on full verification. After nine reuses the next comparison
runs the full checks again. An input change starts qualification again.
Creating `~/.config/quality-manager/automatic/coverage-full-only` disables
group and reference reuse. Removing the marker restores automatic selection.
The existing signed repair and documentation policies remain in force.
Device, confinement, interactive, order-sensitive and unqualified checks
continue to run in full. No cached group can authorize a production edit.

## Evidence and limits

The compiler checks the changed body in the runner's own object directory.
For a separate body with no known owner the verifier goes straight to the
normal project build. The five-project compile trial took 0.6 to 7.9 seconds
per selected compilation unit. This is the time to catch a compilation
failure. A passing test still needs the rest of the runner to link.

The Improve fixture produced 9,394 covered records out of 10,360. A separate
Summary trial exposed a counting difference in generic code. The owner
counts both the aggregate record and each instantiation. The collector
therefore identifies a record by unit, source path, line and occurrence in
the compiler notes. A change to this inventory invalidates the masks.

Reference cache misses use a separate clean workspace. Running candidate
tests can change runtime files and counters, and the launcher deliberately
removes the build tree. Reusable objects stay within a single build. A
sample mismatch disables group reuse for the affected inputs. If the
installed report came from those disputed results, the verifier checks it
again in the clean reference workspace, preserves a prior copy and corrects
the live report if the measured counts changed.

To reproduce the release checks, use the isolated
[Ada coverage group check](../tools/phase12/README.md#verification) in this repository
and Improve's `tools/groups/bin/test_coverage_replay` as described in its automatic
coverage guide. The latter requires the enrolled worker, toolchain identity
and coordinator checker. Neither fixture dispatches a production repair.

**Goal** Reduce the elapsed time and scratch space required to resolve an
open finding. The scheduled cycle should choose the smallest proven set of
checks, explain its choice and recover from missing evidence automatically.
Keep one job running at a time and finish existing findings before discovery.

## Starting point

Improve’s original coverage checks ran a supported test group first, rejected candidates that cannot beat
published coverage and reused a matching full reference. Every accepted
coverage candidate still runs the full instrumented suite. The focused run
discards its counters. Ada Quality Summary currently lacks a group filter.

Model Runner's `tools/phase12/bin/coverage_refresh` stages a project-specific
list of repositories and builds several executable targets before the first
test. The report from `tools/automatic_integration/qm_coverage_report.adb`
contains aggregate counts. Two groups may cover the same lines, so these
counts alone cannot establish what coverage remains after replacing a test.

## Delivery order

### 1. Measure the current path and record scope decisions

- Have Improve record elapsed time for staging, compilation, focused tests,
  remaining suites, reporting and reference checks. Record staged bytes,
  peak scratch space, project, repair type and outcome in the same receipt.
- Have Quality Manager show the selected checks, reason for each reuse or
  fallback, and time to a verified resolution in the existing progress log.
  Separate queue time from execution time.
- Start with a small enrolled project that supports filtering. Collect
  comparable successful, failing and no-gain cases from existing work or
  isolated fixtures. Do not start a new assessment to collect timings.

**Exit check** Each decision can be traced to its inputs and timed against
the current full path. Missing timing data cannot change a verdict.

### 2. Remove unnecessary work before a failure

- Split the pinned collector into explicit stages. Replace the verifier's
  text insertion into shell commands with a versioned collector interface.
- Build the selected runner and its prerequisites first. Delay independent
  report utilities, snapshots and auxiliary executables until needed.
  Add filtering to Ada Quality Summary and verify that the intended test
  actually ran. An ambiguous selector or zero matches selects the full suite.
- Compute the staging list from project files, transitive dependencies,
  generated inputs, fixtures and runtime resources. Compare with the current
  staging list in isolation before removing any input.
- When a reference is needed, evaluate keeping both steps in one
  `tools/phase12/bin/phase12_run` invocation. Restore the original bytes, clear counters
  and mutable fixtures, and let GPRbuild rebuild affected dependants and
  rebind and relink. Require a clean build if isolation cannot be proved.
  Never persist candidate object files across jobs.

**Exit check** A failing selected test skips later work. Clean and incremental
builds give identical verdicts and coverage on the same fixtures, including
a candidate that modifies a runtime file. Retain the clean path whenever
reuse incurs more time or exceeds the launcher's scratch budget.

### 3. Determine affected checks automatically

Build a versioned dependency map from trusted project metadata, Ada build
dependencies, test registrations and declared runtime inputs. Track reverse
dependencies through shared fixtures, generators, generic instantiations,
foreign code and subprocesses. Use observed coverage to add dependencies.
Absence of a previous hit cannot prove independence.

| Change | First checks | Expand the scope when |
|---|---|---|
| Documentation | Relevant examples, links and documentation checks | Content feeds a generator, build, fixture or runtime |
| One test body | Registered case or group | Registration, setup, shared state or test order may change |
| Test helper or fixture | All consuming groups | Consumers are unknown or span the whole runner |
| Production body | Affected units and transitive consumers | Dispatch, elaboration or external effects are unresolved |
| Public specification or shared library | All affected dependants across enrolled projects | The dependency graph is incomplete |
| Configuration | Checks consuming the changed settings | Build flags, toolchain, policy or discovery may change globally |
| Snapshot, device or confinement inputs | Corresponding integration checks | Shared code, environment or mandatory policy requires wider checks |

For mixed changes take the union. Retain every mandatory check. Unknown
impact selects full verification. Missing required hardware or failed
checks remain explicit blockers with the existing recovery path.

**Exit check** Mutation fixtures for each row select every affected check.
Deleting a dependency edge, changing a runner or adding an unknown file
forces conservative verification.

### 4. Reuse verified results and reconstruct coverage

- Partition only runners whose groups can execute independently. Verify
  that the partition covers every registered case exactly once and preserves
  required setup and teardown. Keep order-sensitive suites together.
- Bind each group result to its complete input closure, test membership,
  build and instrumentation settings, tool and policy versions, runtime
  environment and applicable device identity. Keep the whole-project
  identity on the final receipt. Reject stale, incomplete or corrupt entries.
- Collect isolated line identities per production unit and group. Replace
  the old contribution of each changed group and union the remaining hits.
  Recompute executable lines and invalidate all contributing groups when
  a unit's line mapping changes. Include new, removed and uncovered units.
- Store only bounded, verified summaries in private state, with atomic
  writes and eviction. Keep raw counters and scratch builds inside
  `tools/phase12/bin/phase12_run`. A cache miss schedules the missing checks within
  the current job. An incomplete inventory requires a full measurement.
- Preserve the published and matching-reference comparisons, including
  the targeted unit gain. Recheck live inputs before publication. Quality
  Manager must independently validate the evidence and its scope before
  accepting a new receipt format. Preserve existing approval requirements.

**Exit check** Compare exact executable and covered line sets, per-unit
totals, test outcomes and final decisions against clean runs. Include
overlapping hits, lost coverage, deleted tests, equal counts on different
lines, interrupted writes and a source edit during verification.

### 5. Qualify and roll out by project and repair type

1. Run the proposed scope and the clean verifier sequentially on the same
   inputs in qualification. Only the clean result may authorize publication.
2. Require zero unexplained differences, no missed failures and lower
   measured end-to-end time for each enabled class. Report median and
   slow-case times, sample counts, cache hits and peak scratch usage.
3. Enable independent test groups first, then fixtures, production changes
   and configuration as each qualifies. Qualify device and confinement
   reuse separately under the applicable policy. Keep unsupported cases
   on the existing path.
4. Sample accepted scopes for clean rechecks inside the scheduled workflow.
   On disagreement, automatically disable reuse for the affected class,
   invalidate derived evidence, reopen affected work and run clean checks
   before further publication. A versioned full-only setting provides
   immediate rollback without deleting history.

**First milestone** Demonstrate that a failing test-only repair stops before
unrelated builds, a passing repair retains the full verdict, and an unknown
selector falls back automatically. Publish the timing comparison before
introducing persistent group evidence.
