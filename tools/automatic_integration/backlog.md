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

For a read-only check, use the same coordinator lock, set `QM_BACKLOG` to the
durable path and pass `--preview` and the pinned configuration to `qm_backlog`.
The preview reads existing reports without starting assessments or repairs.
