# Automatic qualified integration

The [autonomous recovery implementation plan](phase12-autonomous-recovery-plan.md)
describes proposed work for failures that block assessment, repair or deployment.

The [incremental verification plan](phase12-incremental-verification-plan.md)
describes how to narrow repair checks and qualify evidence reuse.

The [production assessment plan](phase12-production-assessment-plan.md)
extends that work to builds, static analysis, fixtures, conformance and fuzzing.

The user timer polls every five minutes. It supports a fixed candidate or
automatic discovery for the single Phase 12 programme audit.
Enrollment selects the work to watch. Only a separate, current coordinator
approval can authorize application.

For the enrolled programme audit, the timer starts the work through
Quality Manager after installation. No manual plan, health file or
candidate identifier is needed. See [Enrolled services](#enrolled-services).

For a fixed candidate, start the task through Quality Manager using an
approved Improve publication and the coordinator's `Publish_Approved`,
`Queue_Persisted` and `Execute_Persisted` workflow. A direct
`model_runner work execute` skips the original coordinator execution lease.
A later poll cannot recreate it.

The worker links the sibling Quality Manager project. From a staged
`quality_manager` checkout with both repositories under the same parent,
build and test it through the Quality Manager Alire environment.

```sh
alr -n exec -- gprbuild -p -P ../model_runner/tools/automatic_integration/automatic_integration.gpr
../model_runner/tools/automatic_integration/bin/qm_automatic_integration --self-test
```

## Fixed candidate

The two fixed candidate modes use the same ordered arguments.

```text
qm_automatic_integration --inspect DB ISSUER ROOT PROJECT TASK CANDIDATE RUNNER RUNNER_SHA256
qm_automatic_integration --poll    DB ISSUER ROOT PROJECT TASK CANDIDATE RUNNER RUNNER_SHA256
```

Use absolute paths for the existing coordinator database, project root and
Model Runner executable. Supply the coordinator installation identity, native
project and task IDs, immutable export SHA-256 and approved runner SHA-256.
Use `--inspect` to check enrollment without dispatch. This mode reports the
presence of a prepared context and cannot certify that authority remains valid.

Install the executable under `~/.local/lib/quality-manager/automatic/` as
`integration-@BUILD_ID@`, with the first twelve SHA-256 digits as the build ID.
Substitute the reviewed enrollment arguments in
`tools/automatic_integration/quality-manager-integration.service`. Use literal systemd
arguments and escape any special characters. Install the rendered service and
the corresponding timer under `~/.config/systemd/user/`. The enable marker is
`~/.config/quality-manager/automatic/integration-enabled`. Reload the user
manager and enable the timer with `systemctl --user enable --now quality-manager-integration.timer`.
Remove the marker to suspend later dispatches. Stop the timer before changing
an enrollment and review the new identities before restarting it.

Both modes start from the active Improve dispatch for the project directory
and native task. They check the retained plan, revision, Improve task,
work identity and exact native candidate before reading the prepared context.
They repeat discovery after reopening for writing. The poller rejects ambiguous
matches and mismatches in the prepared project, path, task, candidate, issuer
or coordinator lease owner. It reopens for writing only after locating a
prepared context. The existing dispatch API rechecks the active Improve
mapping, independent qualification, integration grant, protection evidence and
fence, and owns the journal and replay. No shell is used to apply patches.
A missing context on matching work leaves the poll idle. A recorded integration
operation makes a repeated poll a successful no-op. Monitor the service with
`journalctl --user -u quality-manager-integration.service`.

Exit code 3 reports blocked enrollment, including a missing active dispatch,
missing candidate evidence or an identity mismatch. The timer keeps checking.
If the run bypassed coordinator execution, start a new coordinator-managed
run and enroll its new export after review. Retrying the old export cannot
recover the original lease. Other errors such as a changed runner exit with 1.

Direct native exports alone have no coordinator work mapping. The poller
cannot create one on the model's behalf, sign evidence, grant approval or
activate production. A new task generation requires its own enrollment.
Successful application still requires the separate post-integration assessment.

## Automatic programme audit

For the base workflow render the release, publish, execute and follow templates with the reviewed
paths, identities and hashes. Install the follow template as
`quality-manager-integration.service` in place of the fixed candidate unit.
The other three retain their names. Use the same user timer and enable marker.
Each tick requests these stages in order. Missing inputs leave the corresponding
stage idle. Each operation checks its own prerequisites because systemd ordering
alone does not establish authorization.

1. **Release** checks the SHA-256 of the concatenated lowercase SHA-256 hex
   digests of `production.json`, `request.json`, `evidence.json` and `policy.json`
   in the review directory, in that order. `--inspect-release REVIEW PIN`
   checks only this pin. Installation repeats deployment inspection, compares
   the canonical plan with `plan.json` (allowing a final LF), and requires
   `install-only.json` and its detached `.sig`. It leaves the running assessment
   release unchanged. The unit stays active after success.
2. **Publication** finds a single approved audit on the enrolled project and
   uses the coordinator journal to publish and queue it. The coordinator must
   already have a current Improve plan and publication approval.
3. **Execution** binds the queued work, generation and effective policy to a
   supervised job. Under `REVIEW/execution/`, `request.json` contains
   `schema_version` 1, `kind` equal to `supervised-audit-execution`, Unix seconds
   `issued` and `expires`, and `work`, `model`, `inspection` and `toolchain`.
   Use `--inspect-execution DB ISSUER ROOT PROJECT REVIEW PIN` to inspect
   the grant document. Execution requires the canonical signed `grant` and
   fresh signed `observations.json`, each with a detached `.sig`. Observations
   use the supervised observations schema with kind
   `supervised-agent-observations`, one worker and positive `model_bytes`.
4. **Follow** discovers the qualified export for `TASK-12E-07` without manual
   candidate enrollment. It allows only the change from `PENDING` plus LF to
   the pinned 571-byte `docs/phase12/supervised-audit.md`. The coordinator
   requires the independently prepared context, qualification checks, live
   lease and separate integration approval. Use
   `--inspect-audit DB ISSUER ROOT PROJECT RUNNER RUNNER_SHA256` for discovery
   without application.

The base units consume externally issued grants. They cannot certify their
own output or activate production.
Check the four user service journals for the last attempted stage. A skipped
condition can leave a unit inactive with a successful result.

### Unattended signing for the enrolled audit

The four optional `quality-manager-audit-STEP-enrolled.conf` drop-ins go in
`quality-manager-audit-STEP.service.d/20-enrolled.conf` after rendering the
same substitutions as the base units. Install them only under explicit
operator authorization. The compiled enrollment binds Quality Manager
`49673e7c6ee9`, Improve `012081e8af4c` and the existing operator public key
through the reviewed release input digest. Publication and execution also
check the enrolled project. Keep the private key outside the checkout.

* The release worker checks the inspected plan again before signing a
  ten-minute install-only grant. It cannot change the active service.
* The publication worker may issue a ten-minute coordinator approval only
  for a stored plan containing the single reviewed audit. It checks the
  project, run, revision, content digest, task and target before signing.
  A mixed plan requires a separate existing approval. The worker never
  grants permission for the other tasks. When the worker signs that single
  audit, it also accepts the mapped native candidate before queueing it.
  It rechecks the signature, mapping, review proof and pending document,
  and matches the native task against the enrolled contract and policy.
  If publication stops after saving the enrolled approval, the next pass
  can reconstruct the temporary signature without prompting the operator.
  It reads the current single-task plan again and matches the original
  operator, work, policy, content, approval digest and ten-minute window.
  A new approval starts after the single-task plan check completes.
  Recovery of a live approval keeps the original expiry and writes no
  duplicate approval. After expiry the enrolled publisher may sign a
  fresh ten-minute approval for the same published audit candidate only.
  It reads the original active dispatch and stored approval, checks the
  enrolled operator, original window and digest, pending document, review
  proof, current native graph, policy, task definition and candidate state,
  and rechecks the current single-task plan. Publication replay must retain
  the original dispatch and authorization ID. Admission validates both
  durable approvals and the fresh signature before accepting the candidate.
  The publisher skips obsolete work if the coordinator has a newer revision
  for the same project and plan, including work already in verification.
  Admission reports an expired approval, a changed dispatch mapping and
  an isolated execution policy denial separately.
  Other approvals alone cannot trigger acceptance. Execution, verification
  and integration still require their own checks.
* The execution worker discovers one queued audit. It validates the enrolled
  project number against its root. Live dispatch and supervision request
  Improve status for that same project and require a matching inspection
  fingerprint. Measurement and qualification also use the project-specific
  request. Non-live requests retain their original portfolio scope.
  The worker checks the pinned
  health profile and binaries, runs the model probe under `tools/phase12/bin/phase12_run`
  and measures peak resident memory. It samples capacity, heartbeat, backup,
  inboxes, coordinator state and assessment availability. It signs fresh
  observations bound to the job, then checks health before signing the
  ten-minute execution grant. Supervision repeats the checks.

### Enrolled services

Build `automatic_integration.gpr` and `audit_owners.gpr` in the same dependency
environment as Improve and Quality Manager. Build Quality Manager's
`native_source_inventories.gpr` and `native_candidate_checks.gpr` against
the enrolled model runner. Install the binaries privately under
`~/.local/lib/quality-manager/automatic/`. Use the first 12 hexadecimal
digits of each binary SHA-256 for its filename suffix and full hashes for
the inventory and checks arguments. Render the health profile path in the
execute drop-in. Install the follow drop-in under
`quality-manager-integration.service.d/`.

Install the plan, measure and qualify service templates with the same
enable marker. The existing timer requests all seven stages in order.

1. After release inspection and installation, plan selects the latest
   complete registered assessment. The planner records a supersession event
   for each unpublished maintenance audit whose assessment is older or
   whose assessed source has changed. It leaves publication already in
   progress alone. If the source has changed, planning waits for the next
   matching assessment. Improve generates a separate plan with one exact
   documentary task. The coordinator reads the saved revision back through
   Improve and journals it. Before signing a new grant, the publisher checks
   that the latest revision still matches the journaled task and content.
2. After supervised execution, measure exports the candidate and checks
   both source inventories before running Ada Quality. The measurement
   service has a private 6 GiB temporary filesystem and cannot read the
   operator key. Retries bind the same operation to the candidate.
3. Qualify reads the original execution lease and checks freshness, scope,
   target, regression, native verification, consumer impact and protection.
   It preserves the original lease while reserving portfolio resources.
   A consumer requiring independent evidence outside this enrollment blocks
   qualification. Only the exact documentary change is eligible for a
   protection grant. A qualified receipt and separate integration approval
   must be retained before follow can apply the change.

The planner owns retirement of the sealed project 5 documentary audit
from baseline 130. When a later project reservation has been released
and the working source has changed, qualification leaves that exact
unqualified candidate pending for the planner. The planner needs a fresh
assessment matching the current source, the original plan binding and
an archive receipt before retiring it. A deferral grants no authority
to qualify or integrate. A live or unrelated lease cannot be reclaimed
by the qualifier.

### Reading the audit recovery journal

Run these read-only checks in the user session that owns the cycle.

```text
journalctl --user -u quality-manager-audit-qualify.service -u quality-manager-audit-plan.service -n 40
journalctl --user -u quality-manager-prepare.service -u quality-manager-automatic.service -n 40
```

- `Stale audit awaiting planner retirement` identifies the deferred work.
  A successful qualifier exit here leaves the candidate pending. The newer
  lease must belong to a different owner and have been explicitly released.
  Reaching its expiry time alone does not satisfy this check.
- `Waiting for a current Quality Manager assessment before audit planning`
  means the planner is waiting for evidence. Check preparation and dispatch
  for the current source fingerprint. Coverage alone is insufficient.
- `Audit plan reconciled for assessment` identifies the run the planner used.
  Check the archive receipt for the old work and the new plan separately.
  Reconciliation alone provides no integration approval.

If `original execution fence expired` recurs, check the candidate identity,
source fingerprint and lease generation. Never reset the lease or reuse a
previous owner's authority.

The services keep temporary grants in private systemd runtime directories.
The release service removes its files after installation because it stays
active. Other directories disappear when their services stop. Stop the
timer, remove the enrolled drop-ins and reload the user manager to withdraw
future unattended signing. Previously issued approvals retain their original
expiry. The running assessment service remains unchanged.

## Bounded corrections

The timer follows the same approved Improve task across attempts. It never
resets the dispatch counter. A fresh export, measurement and independent
review are required for every new generation. The enrolled configuration
allows two executions in total, so a first rejection permits one retry.

* A comparable preliminary Improve result that still fails, or an independent
  Ada Quality comparison showing a regression, can trigger correction. Both
  source freshness and scope must pass. Missing, stale, incompatible or
  inconclusive evidence leaves the candidate in place.
* For the documentary audit, an output mismatch can be detected before
  measurement. The baseline, proof, file set, other contents and permissions
  must still match. No build or integration of the wrong output is attempted.
* Quality Manager records a blocked candidate with a correction intent before
  invoking the native helper. The helper validates the immutable export and
  current workspace, sets the rejected workspace aside through the task API
  and records the reason for the next invocation. A replay must match the
  same generation, candidate and correction ID. The coordinator retains the
  rejected evidence, releases the old execution lease and queues the same
  dispatch in one transaction. Exhaustion enters `Needs_Intervention`.
* Qualified integration still needs all seven checks and separate protection
  and integration approvals. On a subsequent tick the measurement worker
  checks the integrated work against the registered source. A negative final
  result enters `Integration_Recovery`. Automatic rollback is outside this
  delegation.

Build `native_correction.gpr` against the same model_runner SDK as the
native inventory and candidate checks. Install `qm_native_correct` privately
as `correct-@CORRECT_ID@` using the first twelve SHA-256 digits. Supply the
complete hash as `@CORRECT_SHA@` in the measure, qualify and repair units.

### Approved source repairs

Install the three `quality-manager-repair-*.service` units and the
`quality-manager-repair-enrolled.conf` drop-in as
`quality-manager-integration.service.d/30-repair.conf`. They run after the
audit units and remain idle without a signed delegation. The ordinary
repair path has no authority to approve its own publication or integration.
It uses the existing registered project, reviewed deployment and operator
public key. It never uses the documentary audit as authorization for source
changes.

The operator selects one work item in
`~/.config/quality-manager/automatic/repair.json` with its detached
`repair.json.sig` using the existing release artifact signature format.
The JSON object contains exactly nine fields.

| Field | Required value |
|---|---|
| `schema_version` | Integer 1 |
| `kind` | `isolated-remediation-v1` |
| `work` | Exact Quality Manager work identity |
| `content_sha256` | Full Improve `plan-content-sha256-v2:` fingerprint |
| `task` | Exact Improve task ID |
| `policy` | Effective quality policy digest of the work |
| `maximum_attempts` | Positive integer matching deployment settings |
| `issued`, `expires` | Unix seconds bracketing the delegated work |

The execution grant must fit inside the delegation window. Publication also
needs a current approval for the exact Improve plan. The check worker has no
operator private key. It checks all changed paths against the stored task
before measurement and looks up independent protection and integration
grants in the coordinator. A missing grant blocks application. Removing the
delegation stops further ordinary repair ticks. Existing signed grants retain
their expiry.

### Enrolled low-risk source repairs

For `--execute-approved`, install the Quality Manager coordinator monitor
from `tools/coordinator_monitor.gpr` as `repair-monitor-<first 12 hex digits>`
in the automatic binary directory. Add its complete SHA-256 as
`repair_monitor_sha` to the reviewed repair health profile. Pin the full
profile digest in `Observe_Live` when building the integration worker.
Update the execution command, profile and monitor together.

The live worker measures health and capacity before signing the grant and
again after deployment reinspection. It verifies the original grant and
writes the second signed sample to `grant.observations.dispatch` in the
private runtime directory. Both samples bind to the same job. Reinspection
and sampling consume the original ten-minute grant lifetime.

The private `live-agent-observations` receipt carries two UTC timestamps.
`observed` is the oldest health reading, subject to the deployment's
unresponsive interval. The worker samples the host after the model probe
exits and uses the sampler's `capacity_observed` for the shorter resource
window. The scheduler checks both again before dispatch. Externally
supplied `supervised-agent-observations` keep their single timestamp.

The execution command uses `flock -F` so systemd tracks the coordinator's
PID directly. The coordinator publishes a checkpoint in the unit's private
runtime directory after deployment inspection. It binds the checkpoint to
the reviewed deployment and the exact supervised job. The separate monitor
looks up the live unit's main PID and invocation through the user manager
and verifies the checkpoint against that process. An idle unit produces no
repair reading. The system assessment worker retains its own pulse.

The optional per-project user units run after automatic assessment and
require an active reviewed release. A manual repair signature reserves the
pass for the manual workflow. The coordinator lock serializes assessment dispatch, audit planning,
publication and candidate work. Each service releases the lock on exit.
The independent measurement process uses a private 6 GiB temporary
filesystem with no access to the signing key.

The measurement units launch bubblewrap after acquiring the coordinator
lock. They mount the host read-only, allow writes to the registered
Quality Manager state and the enrolled project's `.model_runner` directory,
and mask the operator key with `/run/systemd/inaccessible/reg`. The user
manager must support launching bubblewrap with `NoNewPrivileges=yes`.
Check the mask, the public key, source write protection and tmpfs size
before enabling the units. A failed mount prevents verifier execution.

Build `automatic_integration.gpr`, `audit_owners.gpr` and
`repair_enrollment.gpr` under the Improve Alire environment with the
sibling Model Runner project on the project search path. Run
`qm_repair_tests`, `qm_automatic_integration --self-test` and
`qm_repair_enroll --preview ROOT`. Run `qm_repair_plan CONFIG EVIDENCE ROOT`
for a read-only preview of the first matching finding. Preview does not
grant authority or assert that the assessment is still current.

After explicit production and native permission approval, run
`qm_repair_enroll --enroll ROOT` for each selected project. This adds a
separate workspace kind and all restrictions in a single native
configuration revision. The source repair profile keeps the complete output
of its first confined build for independent qualification. Preview and
enrollment recognize a single retention upgrade from the original
`build[timeout=1800, keep=summary]: alr -n build` to `keep=whole`. All
other conflicting settings are rejected. Only perform the upgrade between
campaigns with the approved enrollment tool. Read-only checks recognize both
profiles. Existing sealed work retains its original checks and evidence.
Enrollment reads the model path from the pinned repair health profile
and binds it to the native headless worker. It sets the matching work
profile and preserves Quality Manager's existing baseline audit profile
only when its context and tool settings match the repair profile.

An older campaign can have reached native execution without a selected
model. The planner checks for an exact first-attempt `execution_error`
with generation zero, an accepted task, no invocation, no workspace or
task lease, and matching Improve publication, source and task revisions.
It reconstructs the original configuration by removing just the two
enrollment fields and checks its fingerprint against the original request.

While holding the coordinator lease and native writer lock, the planner
records the failed preflight against the original journal intent. It
transitions the work through queued to superseded. The assessment driver
retains the terminal event digest with the next grant so subsequent
ticks can distinguish a new request from one already submitted. The
new assessment must pass normal planning and publication checks. The old
receipt and campaign remain in the history. Deploy the updated driver
to all progress readers before enabling this planner.

The timer runs `--check` before planning. The executor can read source,
write only the listed files in the workspace and invoke the fixed build
profile. Network use and arbitrary process execution are denied.

Install private, hash-named executables for the planner, enrollment tool,
integration worker, schema-compatible Improve publisher and qualifier.
Render `quality-manager-low-risk.service` and
`quality-manager-low-risk-measure.service` for each enrolled project.
Set `@LAUNCHER@` to the absolute path of the shared lock file. Use
`tools/phase12-run` when present and `tools/phase12/bin/phase12_run` otherwise.
[Verify the shared lock](../tools/phase12/README.md#checking-the-shared-lock)
before activating the services. The probe waits on the same file lock as
coverage before requesting the coordinator lock.
The execution worker logs the remaining model probe budget and grant
expiry. The probe and any workspace wait share the existing ten-minute
grant. Each launch reserves a full resource sampling interval and one
second for the strict expiry check. An expired grant or a failed model
probe still blocks dispatch. Waiting for the workspace never resets the
deadline. If the CPU is busy, the worker continues sampling under the
same grant. When capacity returns after the health window has closed, it
discards the entire observation set and measures again before signing.
The registry covers `ada_quality`, `ada_quality_summary`, `improve`,
`model_runner` and `quality_manager`. Insert the project name after `low-risk-` in each
installed filename, before the optional `-measure` suffix. Install
`quality-manager-low-risk-enrolled.conf` in the integration service drop-in
directory and `quality-manager-repair-handoff.conf` in the automatic assessment
service drop-in directory. Reload the user manager. A successful assessment
scan queues the units directly. The integration timer also requests them
so interrupted work can resume without a source change. The units require both
`integration-enabled` and `low-risk-NAME.enabled` in the automatic
configuration directory. Removing the latter stops new repair jobs for
that project. The installed publisher must match the additional SHA-256
pin in the integration worker. Rebuild and review both when it changes.

The planner selects one file-specific remediation finding from the latest
assessment. It skips work denied by the effective project policy. Documentation
findings (`DOC-01`, `DOC-02`) take precedence over formatting, complexity,
hygiene and file size findings (`SRC-01`, `SRC-03`, `SRC-04`, `SRC-06`).
Project-wide diagnostics and investigations cannot authorize edits. For
build and dependency problems the planner reports the assessment number,
indicator, tool outcome and review action. It cannot change a manifest,
replace a lock file, suppress a warning or weaken a gate. The exact
file list is defined in `Repair_Projects.Paths`. Each project has
separate root and native identity pins. The coordinator reads the new
single-task plan back independently and records campaign work with a
global remediation identity shared with maintenance. A five-hour signed
delegation binds the work, plan content, task, policy and configured
execution limit. The current enrollment allows two executions. A stale
source leaves the planner without a signed document and the service skips
execution. The temporary files live only for that service invocation.
No portfolio-wide publication is approved.

When a low-risk publication approval expires, its original dispatch keeps
the original approval ID. Before native admission the coordinator checks
the renewed approval and the original against durable records, compares
the complete active dispatch and requires identical scope and publisher.
The signed repair delegation is checked separately. Audit admission still
requires the original approval ID.

### Failed preparation

For Improve, the collector first builds the coverage executables, then runs
a compile-only pass over the project with `-c -u`. This produces gcov notes
for production units outside the executables' dependency closure. They
remain in the inventory even if they receive no hits. The report still
requires a unique object and complete source records for each unit.
Quality Manager routes missing, ambiguous or incomplete gcov records to
remeasurement. A complexity finding cannot explain an absent object file.

The assessment driver invokes the pinned `qm_incident_plan` from
`audit_owners.gpr` through `tools/phase12/bin/phase12_run`. Its arguments are the
enrolled root, current source fingerprint and incident digest. It checks
the fingerprint before and after scanning. For a scoped complexity finding,
the planner examines locally available upstream commits that touch just
that file and whose parent bytes match the working file. It stages the blob
only in private scratch and checks static metrics. Leading spaces on
exemption lines are ignored for diagnosis only. The integration gate still
compares the original lines exactly.

The response binds the proposed investigation to the incident and the
exact file digests. It carries no authority to run upstream code, modify
the checkout or mark the assessment complete. Consumption of this proposal
by an independently authorized engineering worker remains open.

When a live agent dispatch is refused for memory pressure, the execution
worker records the measured model peak plus the configured agent and host
reserves in the user's runtime directory. The journal includes required
bytes, available bytes, the shortfall and both configured allowances.
The live audit checks this estimate after finding queued work and before
requesting deployment inspection. The low-risk timer checks current
Linux available memory against this estimate before taking the coordinator
lock. It skips planning while memory remains short. The hint expires after
one hour and is scoped to the project path, configuration and health profile.
Missing or unusable readings fall through to ordinary admission. A favorable
reading cannot replace the signed observations or reserve capacity.

Install the Quality Manager recovery timer template and recovery drop-ins
as described in its `docs/phase12/automatic-assessments.md`. Install changes
to the command list when the repair service is idle. A signed stage waits
at most one full delegation lifetime for the coordinator lock and checks
authority again after acquisition. A measurement retains its shorter service
deadline. Neither deadline extends the grant.

Before systemd removes the private runtime directory, the recovery hook
checks the signed expiry. An expired delegation or an interrupted service
schedules a fresh planning pass after 90 seconds. A measurement schedules
its parent service. The planner may issue a new signature only after
checking the current assessment, project, enrollment and existing work.
Manual grants stay outside this flow. The independent preparation timer
can collect coverage for another project during a repair. Publication,
execution and integration still use the coordinator lock.

With the parallel assessment driver, unrelated low-risk services can take
that lock during the producer call. The assessed project is excluded by a
runtime marker. The unit checks it at admission and the planner checks it
again after acquiring the lock. The coordinator separately reserves the
project's execution and integration leases until it can verify the returned
evidence. Deploy the matched planner and user unit with the parallel driver.

A low-risk candidate needs matching independently captured inventories
and exactly one changed regular, non-executable file. Documentation changes
may only insert standalone comment lines. Compilation, target, regression,
scope, freshness, protection and consumer checks remain mandatory.
The qualification worker checks the signed delegation and exact scope
again before granting protection and integration. An existing manual
isolated repair delegation cannot be used in low-risk signing mode.
Missing downstream evidence, source drift, ambiguous work, exhausted
attempts or recovery states block further mutation. The next measurement
verifies the integrated source. This enrollment does not change policy,
publish releases or push source changes.

### Coordinator enrollment for restricted repairs

Use `qm_repair_policy --inspect COORDINATOR ROOT` to check the native identity,
coordinator revision, effective policy digest and permissions. The one-time
operator command `--enroll` checks the pinned prior revision and policy
digest for each project. With explicit operator authorization,
`--review-protected COORDINATOR ROOT` accepts only revision 3 and the
matching effective digest for Ada Quality, Ada Quality Summary or Model
Runner. It changes the relevant permissions to require human authorization.
The timer never invokes either command.

All five projects remain supervised. Publication requires an approved plan,
and execution and integration retain their authorization checks. Ada
specifications require a public API grant even for comment insertions.
Ada Quality, Ada Quality Summary and Quality Manager also require a quality
infrastructure grant because their source filenames contain `quality`.
The enrolled signer verifies the exact path, source inventories, single
task, independent measurements and consumer checks before issuing grants.
It only accepts inserted standalone documentation comments in specifications.

Run the update under the same coordinator lock as the timer. Read back the
new revisions and effective digests, pin them as `revision3`, `revision5`,
`policy3` and `policy5` in the assessment profile, and verify the profile
with the driver's `--check` command before reloading the user service.

## Local progress reports

Install `quality-manager-progress.service` and `quality-manager-progress.timer`
from `tools/automatic_integration` in the user unit directory. Reload the user
manager and enable the timer with `systemctl --user enable --now quality-manager-progress.timer`.
While integration is enabled, it records a snapshot on the hour and half hour.
Read it with `journalctl --user -u quality-manager-progress.service --since=-31min -o cat`.

The report lists queued jobs, failed units, worker state and cumulative CPU
time, up to 16 recent milestones and the latest monitor reading within two
minutes. An empty milestone list is normal during a long assessment. A failed
unit can reflect an earlier attempt until the next run. The report reads
systemd and the journal without opening coordinator stores or taking a lease.
It stays on the host and provides no qualification credit.
