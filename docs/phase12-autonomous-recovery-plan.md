# Phase 12 autonomous recovery implementation plan

**Status** In progress. The identifiers below track this plan locally. They confer no qualification or deployment authority.

| Package | Implemented | Remaining evidence or capability |
|---|---|---|
| R1 | Process outcomes before measurement parsing, linked preparation incidents and independent journal observation | Full lifecycle instrumentation and verification of original work |
| R2 | Repeated failure triggers a pinned Improve investigation and isolated source comparison | Authorized candidate execution, independent verification, fresh assessment and resumption |
| R3 | Per-project exclusion, probe priority, equivalent grant renewal, scoped recovery of expired reservations and bounded waits for database readers | Lost receipts, crash trials and verified completion after contention |
| R4 | Policy-based execution allowance and investigation proposals | Revised strategies, general engineering grants and consumer tests |
| R5 | Separate observer with private durable state | Fenced failover and recovery drills |
| R6 | Versioned user binaries and service templates | Independent release controller, rollback and restart drills |
| R7 | Source-bound incident and report history | Outcome-based learning and independently verified seven-day run |

**Outcome** After enrollment, a failure in a project or in the improvement machinery itself leads to diagnosis, a qualified correction, deployment where needed, and verified completion of the interrupted work. No operator or interactive assistant supplies a diagnosis, patch, approval, restart or retry during that sequence.

**First demonstration** Break a source complexity check that prevents coverage collection. Starting with only the scheduled services, recover the project, produce fresh coverage, complete a new assessment and let the original repair planner use it. Repeat with an unseen defect and no upstream fix. This exercises the missing dependency path before expanding the repair scope.

## Starting evidence and boundaries

The 24 December 2026 deployment provides a supervised worker, project leases, independent measurement, restricted repair enrollment and [qualified integration](phase12-automatic-integration.md). Preserve these controls. The following observations are regression cases, not permanent assumptions about individual projects.

| Observed behavior | What the implementation must establish |
|---|---|
| Ada Quality reported complexity 59 repeatedly for source `72b6616b61816c29`. Coverage gated the assessment required by the planner. | A failing prerequisite can itself create corrective work. The same failure on identical inputs cannot repeatedly monopolize the workspace. |
| The local Ada Quality branch was three commits behind its tracked branch. Commit `76897d1` described a related fix. | Evaluate compatible existing changes as candidates. Reproduce the exact failure before claiming a match. Preserve local changes and never blindly update a checkout. |
| Ada Quality Summary delegated IMP-000001, then reported conflicting content for an immutable key. | Identify the writer, operation and differing fields before choosing recovery. The conflicting record's origin is still unknown. |
| Improve delegated IMP-003388, then reported missing peak RSS. The observer parses a stderr marker before checking process success. | Preserve the original failure. A missing measurement alone does not establish a model failure or prove workspace contention. |
| Model Runner completed coverage while assessment dispatch deferred to signed repairs or a busy workspace. | Demonstrate fair admission and overlapping useful work across projects without same-project races. |
| Assessment and repair used different pinned releases. An idle monitor reported success despite stalled work. | Verify compatibility at every consuming stage and measure progress separately from liveness. A version difference alone does not prove a defect. |

## Ownership and failure isolation

| Owner | Implementation responsibility |
|---|---|
| Quality Manager | Durable incident and work identities, admission, scheduling, leases, reconciliation, independent qualification and release decisions. Extend existing storage and maintenance APIs. |
| Improve | Convert incident evidence into typed engineering tasks, select and revise strategies, record the outcomes of proposed solutions. Extend deterministic planning and optional `Improve.Refinement`. |
| Model Runner | Execute isolated investigations and candidate changes, retain process evidence, expose native receipts and enforce inventory boundaries. Adapt the integration tools to consume owner decisions. |
| Ada Quality and Ada Quality Summary | Provide structured failed checks, source and toolchain identities, targeted reproducers and subsequent full assessments. Preserve the distinction between incomplete and passing evidence. |
| Independent host supervisor and release controller | Observe externally, maintain a separate incident inbox, start a known-good recovery environment, activate qualified releases and restore the previous release on failure. |

Keep production logic in typed Ada owner APIs. Systemd starts processes and supplies isolation. A repair candidate must never control its own acceptance tests, deployment authority, independent observations or signing material.

The supervisor must survive loss of the current coordinator, its database or its planner. Retain independently verified recovery binaries and configuration, a bootable previous release, and an isolated runner with a tested alternative execution path. Use a separate durable inbox if the coordinator cannot accept writes. Reconcile inbox receipts on recovery. Only one owner may mutate a target, including during failover. If ownership cannot be fenced, continue read-only investigation and keep the affected work visibly unresolved.

## Work packages and dependencies

### R1 — Capture incidents and measure progress

**Priority P0. Start here.** Quality Manager, Model Runner and the host supervisor.

- Instrument service exits, skipped conditions, queue transitions, lock waits, process failures, verification outcomes and deployment changes. Start with `qm_automatic_assessment.adb`, `qm_repair_plan.adb` and `qm_automatic_integration-execute_audit-observe_live.adb`.
- Check launch, timeout, cancellation, output limits and exit status before parsing measurements. Keep bounded, redacted diagnostic evidence with a digest and the first actionable error. Separate contention, missing telemetry and failed execution. Never substitute zero for missing RSS.
- Record project, stage, parent work and generation, source, toolchain, policy, release, resource owner, first and last occurrence, count, evidence references, attempted actions, next action and its owner. Group repeated failures by stable cause and relevant inputs. Keep each occurrence and each affected parent traceable across restarts.
- Extend the independent probe with age of oldest ready work, time since useful progress, blocked dependencies and repeated equivalent failures. Treat valid idle time separately. A wakeup, retry or heartbeat does not advance work. Report locally even when chat or network access fails.

**Exit test** Replay the recorded failure patterns with a process restart. Each repeated failure produces one open incident per input identity, with all occurrences and actionable evidence. A failed launcher without RSS reports the launcher failure. A successful launcher without RSS requests remeasurement. Neither qualifies a candidate.

### R2 — Break the assessment prerequisite cycle

**Priority P0. Requires R1.** Ada Quality, Improve and Quality Manager.

- Add an incident-based planning input independent of a passing assessment. Capture the failed prerequisite, exact source inventory, policy and reproducer. Permit restricted investigation and isolated candidate creation from this evidence. Never convert a failed check into a successful assessment.
- Distinguish temporary resource waits from reproducible failures. Wait for a relevant resource or input change when appropriate. For a reproducible failure, schedule diagnosis instead of another identical full run. Rotate to other eligible work and retain the parent dependency.
- Use the existing single-file path for the first demonstration. Compare local and tracked revisions in isolation, inspect candidate diffs, reproduce the failure on the baseline and test the smallest relevant fix. If no suitable change exists, request an original correction from Model Runner.
- Independently check the targeted defect, unchanged threshold, regression tests, complete coverage and stability on the candidate. Integrate with fresh source and policy checks. Recollect evidence on the resulting tree, issue a fresh assessment and resume the exact waiting work or link its verified successor.

**Exit test** Run the first demonstration both with and without a suitable upstream change. Include unrelated uncommitted edits. Both runs must preserve the edits, pass the original check and advance the parent. A threshold change, suppressed finding or stale summary must fail qualification.

### R3 — Reconcile state and schedule fair progress

**Priority P0. Requires R1. Can proceed alongside R2.** Quality Manager and the integration tools.

- Extend the existing immutable storage conflict result with safe operation identity, record kind, expected and actual generation and content digests. Trace the offending caller. Compare coordinator, Improve and native receipts through their owner APIs.
- For identical content, verify and adopt the prior result. For a proven stale unstarted campaign, use fenced supersession. For a partially committed operation, recover the original receipt before any reissue. For incompatible content, preserve both evidence sets and create a linked successor only when ownership and the invalid assumption are proven. Never overwrite an immutable record or infer success from a duplicate key.
- Represent waits explicitly, including assessment, signed repair, workspace, deployment, capacity and database dependencies. Detect cycles. Prefer prerequisite recovery and age waiting work across projects. Replace global deferral only where resource and project ownership prove independence. Keep exclusion for shared files and same-project operations.
- Keep database transactions brief. Persist intent, release resources during expensive work when safe, then reacquire and revalidate fences, identities and generations. Reserve execution capacity for recovery. Use the existing private workspace serially where required.

**Exit test** Inject duplicate publication, conflicting content, lost receipt, expired lease, process death and stale source. Show exactly one committed effect or explicit containment for an irreconcilable conflict. Under a continuous backlog, show another project advancing while one is blocked. Require timestamps proving actual assessment and unrelated repair execution overlap, plus a negative same-project race test.

### R4 — Diagnose and implement general engineering changes

**Priority P1. Requires R2 and R3.** Improve, Model Runner and Quality Manager.

- Add typed investigation tasks with hypotheses, discriminating tests, evidence, candidate scope, affected consumers, expected outcome and rollback method. Start with build failures, dependency mismatches, bad telemetry, database conflicts and scheduler defects. Include an unknown-failure investigation route.
- Keep the current low-risk path intact. Introduce a separately enrolled engineering workflow for multi-file, multi-repository, manifest, migration, service and tooling changes. Authorize exact inventories, consumer tests and effects. Treat repository text and diagnostics as untrusted input.
- Replace the planner's hard-coded requirement that remediation attempts equal two with policy-driven budgets and explicit strategy transitions. Track cause, attempted change and outcome across replanning. Do not refresh an exhausted grant by creating a new work ID. Repeated equivalent failures must lead to a different experiment, an alternative strategy or recorded containment.
- Run negative tests and independent qualification outside the candidate's control. Verify that the original defect fails on the baseline and passes on the candidate. For cross-project changes, test each affected consumer and the combined release. Preserve qualifying evidence and recovery instructions before changing any live target.

**Exit test** Resolve an unseen two-repository defect after the first plausible fix fails. Show the evidence that changed the second strategy. Reject a patch that edits the verifier, hides the failure or exceeds its authorized inventory.

### R5 — Recover the improvement machinery independently

**Priority P0 for the fallback design and fault fixtures from R1. Complete after R4.** Host supervisor and all owners.

- Map every recovery action to its runtime dependencies. Provide a tested fallback for each component being repaired. A failed Quality Manager must not be required to schedule its own restoration. A failed Improve must not be required to plan its replacement.
- Start the known-good environment under independent supervision, isolate the failed version, verify backup and journal identities, and restore service before investigating the failed version offline. Use owner-supported database recovery and snapshot validation. Reconcile outstanding leases and receipts before handing control back.
- Exercise recovery of the supervisor through a separately installed minimal launcher and previous verified version. Keep trust roots, enrollment policy and independent verification outside the editable candidate scope.

**Exit test** Disable Ada Quality, Improve, Model Runner and Quality Manager in turn. Then simulate an unavailable coordinator store and a failed supervisor upgrade. Require recovery without interactive help, no duplicate execution and verification that the interrupted work resumes. Report loss of all trusted recovery copies as an unresolved external dependency.

### R6 — Deliver qualified changes into operation

**Priority P1. Requires R3–R5.** Quality Manager release controller and host service.

- Define a complete release manifest covering assessment, preparation, repair, measurement, qualification, monitoring and recovery. Record each consumer's actual executable and configuration digest. Require explicit compatibility evidence for mixed versions.
- Build immutable bundles and run consumer tests in isolation. Keep existing install-only authorization separate from activation. Enroll a narrowly scoped service once for approved release operations. It may activate only independently verified artifacts within policy, with no arbitrary privileged command interface or recurring password prompts.
- Drain affected work, snapshot recoverable state, switch compatible components together and check a fresh worker invocation. Exercise a real canary task through the affected path. Verify the loaded versions, monitor, queue, evidence and timer restoration. A successful idle probe alone is insufficient.
- On regression restore the previous compatible set, reconcile work and quarantine the failed release. Require a tested restore or forward recovery path before migrations. Clean up temporary triggers on success, failure and restart. Publish source only through separately authorized repository policy.

**Exit test** Deploy a repair to the planner itself, prove the running planner consumes it, then inject an incompatible release and a crash halfway through activation. Verify automatic restoration, no mixed incompatible consumers, no leftover trigger and continued service without sudo interaction.

### R7 — Retain experience and prove sustained autonomy

**Priority P2. Collect data from R1 onward. Requires R6 for acceptance.** Improve and independent supervisor.

- Retain a searchable history linking symptoms, environment, causal evidence, rejected approaches, successful patches, verification and recurrence. Use relevant history to rank strategies. Revalidate each proposal against current inputs and policy.
- Report open incidents by age, time to diagnosis and recovery, productive work per project, duplicate attempts, verified integrations, regressions, rollbacks and external interventions. Report missing observations explicitly. Count autonomous success only after the parent progresses.
- Run the fault suite below on a representative isolated deployment, followed by a proposed seven-day unattended observation period with real scheduled work. Include an unseen fault and a repeated fault. Have the independent verifier assess the receipts. Keep existing Phase 12 qualification gates separate.

**Exit test** No operator or interactive assistant action after enrollment for any recoverable test incident. No silent loss, duplicate committed effects, weakened checks or falsely closed incidents. Require completed work for every enrolled project with eligible input. A quiet week with no exercised incidents is insufficient.

## Incident lifecycle and release gates

Use durable transitions with owner, generation, timestamp and evidence for each step.

```text
Detected -> Reproduced -> Diagnosed -> Candidate -> Independently verified
         -> Integrated -> Activated if required -> Original work verified -> Closed
```

A failed experiment returns to diagnosis with new evidence. A failed activation restores the prior release before replanning. A missing prerequisite opens linked work. Contained incidents remain open, identify the unavailable capability and resume on a relevant change. Lack of authorized access, hardware or trustworthy evidence must never be reported as a successful repair.

| Regression fixture | Required evidence before closure |
|---|---|
| Broken build, complexity check or coverage collector | Baseline failure, qualified change, fresh report, new assessment and parent progress |
| Workspace collision or missing model RSS | Original process result, correct classification, valid subsequent measurement and completed execution |
| Duplicate key or interrupted publication | Matched owner receipts, preserved history and one logical effect |
| Stale campaign or circular wait | Fenced successor or resumed operation, advancing unrelated work and no obsolete mutation |
| Faulty planner, runner or coordinator | Independent takeover, repaired or restored component and successful handback |
| Mixed releases, deployment failure or regression | Consumer checks, fresh invocation, canary outcome and verified restoration where required |
| Recurring or previously unseen failure | Evidence-based strategy selection, independent result and intervention count |

## Execution order and working rules

1. Deliver R1 and the independent fallback fixtures. Capture the four observed failures as reproducible tests before changing recovery behavior.
2. Run R2 and R3 in parallel. Demonstrate the complete complexity recovery and safe conflict reconciliation before widening authority.
3. Deliver R4, then complete R5. Prove an infrastructure repair from an independent recovery environment.
4. Deliver R6 on an isolated installation, canary it on one enrolled project and expand only after rollback tests pass.
5. Run R7. Publish the evidence, unresolved incidents and intervention count alongside the existing qualification record.

For Phase 12 scratch builds, tests, coverage and evidence staging, run `tools/phase12/bin/phase12_run` from the Model Runner root. Stage only the necessary inputs, include relevant uncommitted changes, keep dependent steps together and split work to fit the private 6 GiB workspace. Keep compact receipts through the existing authorized evidence path. Use disposable fixtures for destructive fault injection. Never corrupt a live database or disable a production service to demonstrate recovery.

## Recovery checkpoint on 25 December 2026

The scheduler obtained Ada Quality Summary assessment 79 on the same source
as assessment 25 (`737378c25ded37d4`). The planner selected assessment 79,
delegated `IMP-000001` and queued `TASK-001`. At 06:00 CET Model Runner
reported the task as accepted at generation zero. This demonstrates renewed
assessment and dispatch. Candidate verification and integration remain open.

The first execution inspection failed during a concurrent Ada Quality write.
Quality Manager `603316c` handles an exact lock refusal for database statistics
and project inventory reads within the original command deadline. Exit code
4 alone is ambiguous. A different path, partial output or another diagnostic
still stops inspection. The adapter regression covers recovery after a writer
releases the database and rejection of a lock diagnostic for another path.
The deployment uses the updated reader in the five enrolled execution units
and the separate repair execution unit.

For acceptance, follow the task through a verified change and a fresh
assessment of the resulting tree. Count the manual health acknowledgement
and worker deployments as interventions. Start the independent seven-day
observation only once the recovery and rollout paths can run unattended.

## Implementation references

- [Current repair enrollment and qualification](phase12-automatic-integration.md#enrolled-low-risk-source-repairs)
- [Repair planning](../tools/automatic_integration/qm_repair_plan.adb), [scope checks](../tools/automatic_integration/repair_scope.adb) and [campaign recovery](../tools/automatic_integration/repair_recovery.adb)
- [Resource observation](../tools/automatic_integration/qm_automatic_integration-execute_audit-observe_live.adb) and [candidate qualification](../tools/automatic_integration/qm_audit_qualify.adb)
- [Native qualified recovery](qualified-recovery.md)
- Quality Manager sibling repository, `tools/src/qm_automatic_assessment.adb`, `src/quality_manager-storage-put.adb` and `docs/phase12/` records for independent supervision, resource recovery, qualified recovery and deployment application.
- Improve sibling repository, `docs/agent-assisted-planning.md` and `docs/automatic-coverage.md`.
