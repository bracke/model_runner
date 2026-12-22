# Automatic qualified integration

The user timer polls every five minutes for one enrolled immutable candidate.
Enrollment selects the work to watch. Only a separate, current coordinator
approval can authorize application.

Start the task through Quality Manager. Use an approved Improve publication
and the coordinator's `Publish_Approved`, `Queue_Persisted` and
`Execute_Persisted` workflow. A direct `model_runner work execute` skips
the original coordinator execution lease. A later poll cannot recreate it.

The worker links the sibling Quality Manager project. From a staged
`quality_manager` checkout with both repositories under the same parent,
build and test it through the Quality Manager Alire environment.

```sh
alr -n exec -- gprbuild -p -P ../model_runner/tools/automatic_integration/automatic_integration.gpr
../model_runner/tools/automatic_integration/bin/qm_automatic_integration --self-test
```

The two operational modes use the same ordered arguments.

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
