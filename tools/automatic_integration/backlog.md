# Finish existing issues before discovery

The serial quality cycle reads the coordinator and completed registered assessments
under the coordinator lock. It stores the first set of outstanding findings in
`~/.config/quality-manager/automatic/backlog-v1`. Each subsequent capture removes
findings that a completed check no longer reports. Failed checks preserve their
previous findings. Indicator-level issues use the rule and indicator so a change
to the evidence text alone cannot retire an issue.

Run the reader built by `baseline-backlog` with `--health-notices` and the
same pinned production configuration under the coordinator lock to inspect
blocked dispatch. It opens the supervisor database read-only and verifies
the stored health occurrence before listing affected components. Compare the
pending count and IDs with `notifications list` before and after the check.
It does not print raw evidence, acknowledge alerts or update the backlog.

A bound campaign or dispatched job takes priority, including recovery after a
restart. Otherwise only projects with remaining issues can refresh prerequisites
or request assessments. Verification can report additional findings. The planners
defer those findings until the old set clears. A coverage poll requires all
current coverage findings to belong to the admitted set. A blocked issue can
keep discovery paused indefinitely. Existing authorization checks still apply.

## Evidence required for each project

The third snapshot format preserves the original finding keys, assessed
source fingerprints and evidence requirements. It adds a per-project record
for documentation coverage. The reader accepts both earlier formats.

* `SOURCE_ONLY` allows a registered assessment when an existing repair needs
  a new source baseline or a native enrollment event requires reconciliation.
  The driver skips coverage collection and checks that both the source and
  report stayed unchanged during export. The assessment worker still runs its
  standard checks. Missing or stale coverage remains unavailable. The resulting
  source evidence can support replanning without verifying a coverage incident.
* `HOLD` leaves registered assessment and coverage preparation idle. Separate
  candidate measurement, handoff recovery and verification can still proceed.
* `FULL` keeps the normal evidence requirements for registered verification,
  outstanding coverage work once source repairs are exhausted, and discovery
  after the queue clears.

## Changed project baselines

A verifying campaign or enrolled programme audit keeps its project active.
The early audit check compares both the registered source and Improve's
working fingerprint. A working-only change leaves the native receipt
intact and stops renewal of the stale verification lease.

After an approved retirement the backlog reads the terminal candidate
and checks its archive receipt against the lease owner. While that audit
is the latest one and the documentary target remains pending, the project
stays active. The assessment driver consumes the archive event once when
the latest assessment still has the retired run ID. The new assessment
gives the replacement a distinct work and dispatch identity. Only after
the run advances can ordinary audit planning resume. This grants no
publication, execution or integration permission.

When the registered source differs from the latest assessment, the backlog
requests a refresh. This is separate from permission to publish another
plan or retire a sealed candidate. A verifying audit can request an
assessment even when its run is outside the approved archive list.

The measurement and qualification owner compares the current project
fingerprint with the planned source before deployment inspection and
again at admission. A mismatch preserves the candidate and reports both
fingerprints. After reassessment the repair planner withholds a grant for
the superseded baseline. Existing archive checks still require an exact
authorized archive, candidate, plan and released lease. Post-integration
verification continues against the applied source.

## Documentation coverage

The measurement service checks the complete inventory against the approved
one-file documentation plan or the exact enrolled audit replacement. A change
to executable text or an additional file disqualifies the repair from reuse.
The bound registered TST-03 verdict, covered and total counts, source and
toolchain must agree with the report. The candidate retains the verdict,
including any violation, with the original source and report digest in its
evidence. The other candidate checks still run.

After integration the scheduler reads the qualified candidate's exact
assessment, request and manifest. Only the matching integrated source can
inherit the measured aggregate counts. The derived summary records the
previous source and SHA-256 in `documentation_predecessor`. This does not
count as a successful collector retry. Missing proof or a changed report
requires the normal collection path.

The read-only fixture test `qm_documentation_test.adb` takes a reporting
database, a registered run number and its original gcov summary. Run it
inside `tools/phase12/bin/phase12_run` with assertions enabled.

## Deployment

### Single-project assessments

Apply `scoped_assessment.patch` to a private copy of Quality Manager when
building both `qm_assessment_request` and `quality-manager`. After checking
executable and database identities, the requester resolves the registered
path to one eligible project. The worker verifies the signed request before
using that ID. Both inspect `improve status --project ID` and require exactly
one matching result. The ID contributes to the inspection fingerprint.
An idle worker skips status. Portfolio deployment checks still use `--all`.

Run the native deployment fixture from the Model Runner checkout with

```sh
tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" scoped
```

Install the reviewed worker through the signed deployment process. Switch
the system worker and the requester's pinned profile together under the
coordinator lock when the supervision queue is empty. A queued request
from an older portfolio inspection has a different fingerprint. Let it
finish before switching.

On this host, install `84-assessment-drain.conf` under
`/etc/systemd/system/quality-manager-assessment.service.d/` while idle and
reload the system manager. Check the absolute grant path, the availability
of inotifywait and the service stop timeout before installing elsewhere.
The timer can fire during an assessment. On exit, stop-post watches the
grant while the driver verifies and retires the handoff links. The driver
removes the grant last. A pending tick then sees an empty queue. If cleanup
stalls, the watch times out after 45 seconds. The driver retains exclusive
responsibility for link removal and recovery. No guard is disabled.

Install `86-assessment-admission.conf` in the same directory for the
two-stage driver. Keep the existing enablement and timer conditions.
Only a fresh intent may start a worker. The driver waits for its heartbeat
before publishing the observation signature, observations and final request,
in that order. Cleanup removes the request and intent before the signature.
Consequently a queued wakeup cannot start another worker for a submitted
request, even after the stop wait expires. After an interruption the driver
withdraws partial handoffs or reconciles the submitted operation under its
lock. A driver that submits requests before worker startup would require
a different admission rule.

For the dispatch and settlement driver, apply
`assessment_dependency_refusal.patch` to the private Quality Manager copy
and run `qm_automatic_assessment --self-test`. The driver recognizes the
specific dependency-evidence error produced while binding a request.
It can retire that attempt only after checking the original signed request,
first dispatch, empty evidence, released capacity, idle queue and absence of
both the operation journal and measurement. An existing or ambiguous producer
operation still requires reconciliation. Restore missing dependency inputs
before the next assessment.

### Backlog services

Use the matching Quality Manager backlog package and assessment driver. Build
`qm_backlog`, `qm_repair_plan` and `qm_audit_plan` against their enrolled deployments.
Render `@BACKLOG@` and `@DRIVER@` as absolute executable paths and `@CONFIG@` as
the pinned repair production configuration. Install each named backlog drop-in
under the corresponding user service as `98-z-backlog.conf`, after settlement.
Use `quality-manager-plan-backlog.conf` for the audit planner and all five low-risk
services and update their planner executable paths together.

Preparation and post-dispatch reconciliation invalidate the runtime copy before
capturing. Only a successful capture publishes a readable copy. The durable file
survives reboots. Keep it across upgrades. A missing or corrupt runtime copy
stops admission until a successful capture. The signed handoff, settlement and
verification services retain their existing recovery procedures.

When upgrading the assessment driver, update both `98-z-backlog.conf`
driver paths as well as the base units and settlement hook. Verify the
effective `ExecStart` for preparation and dispatch after reloading systemd.
The drop-ins override the base commands.

During withdrawal the driver returns failure while the worker is draining.
This skips the automatic service's post-dispatch database capture. The
signed grant keeps the other stages paused. The next cycle reconciles
the grant before loading the volatile backlog, including after a reboot.
Successful recovery ends dispatch so capture runs before any new admission.

For a read-only check, use the same coordinator lock, set `QM_BACKLOG` to the
durable path and pass `--preview` and the pinned configuration to `qm_backlog`.
The preview reads existing reports without starting assessments or repairs.

For a verified candidate whose source changed, wait for a newer assessment
matching the current project fingerprint. The scoped `--replan-verified`
mode also supports a separately approved working-source replacement
whose candidate and archive are pinned in `working_replan.ads`. It checks
the recorded plan, execution lease, candidate, proof and preserved archive
before superseding the stale work. Summary also requires the same eligible
finding to be present exactly once. The replacement needs its own approval.
Neither a refreshed assessment nor an archived candidate counts as a repair.

The backlog preview reports the logical and native IDs of published
campaigns. Check these IDs when publication succeeds but readiness fails.
Improve can reuse an earlier native task when both the logical ID and
contract match. A cancelled task remains terminal even after a new grant.

The scoped `--replan-published` mode accepts only the recorded Summary
publication for assessment 146. It checks the archive and cancelled state,
dispatch binding, absence of any execution attempt, operation journal and
native invocation before superseding the publication. It retains the
prior evidence. A replacement needs a newer assessment because the
coordinator derives the work ID from project, run, finding and workflow.
The backlog reader recognizes the exact supersession receipt. A source
match alone cannot trigger a new run in the current assessment driver.

For an executing maintenance assessment, the preview looks up the
original producer request. An absent producer has no allocated run.
This result cannot serve as a failure receipt or authorize a new request.
