# Finish existing issues before discovery

The serial quality cycle reads the coordinator and completed registered assessments
under the coordinator lock. It stores the first set of outstanding findings in
`~/.config/quality-manager/automatic/backlog-v1`. Each subsequent capture removes
findings that a completed check no longer reports. Failed checks preserve their
previous findings. Indicator-level issues use the rule and indicator so a change
to the evidence text alone cannot retire an issue.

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
