## Ada automation

Do not create, generate, or run scripts. This applies to builds, tests,
fixtures, coverage, benchmarks, releases, service setup and one-off work.
It includes temporary files, inline interpreter commands, generated wrappers
and scripts supplied by other projects. Do not copy or restore retired scripts.

Run compiled tools directly with explicit arguments. Use Alire and GPRbuild
for builds. Implement missing automation in Ada 2022 and document the new
executable and its tests. Keep service commands and examples script-free.
If an enrolled job still depends on a legacy script, preserve its lock and
evidence and report the migration dependency. Do not start a legacy job,
change a running deployment or bypass digest checks.

## Vision reference checks

Build `tools/reference/qwen_reference.gpr` and run `tools/bin/test_video_reference`.
For video comparisons, use the compiled `record_qwen_vision` with the original
checkpoint and tokenizer. Keep its inference independent of Model Runner.
See [reference checks](tools/reference/README.md#qwen35-video-comparison).

# Phase 12 disk usage

Run Phase 12 scratch builds, coverage, benchmarks and evidence staging from
the repository root through `tools/phase12/bin/phase12_run COMMAND [ARG ...]`.
For the initial build, follow `tools/phase12/README.md`. This Linux
launcher uses bubblewrap and flock. It starts in a private 6 GiB /tmp that
disappears on exit, including failed runs. The checkout is read-only and
available as `$PHASE12_SOURCE`. Stage only the inputs needed for one step.
Run the observer checks from the repository root with this command.

    tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" observer

Include relevant uncommitted changes explicitly when testing them. Keep
dependent commands together inside one invocation. Return small summaries
on stdout. Avoid unbounded output redirection, duplicate build archives,
per-attempt checkouts and coverage dumps in persistent storage.

If isolation is unavailable or a step exceeds the limit, split the work or
report the blocker. Do not retry with unrestricted host scratch space.
Device tests that need a normal host session require separate planning.

# Phase 12 monitoring

The Codex scheduler is useless for monitoring this host. It cannot run
every 30 minutes, and scheduled checks have failed to access the host's
systemd services and journal. Do not schedule or resume Codex monitoring.
Check the live user and system services and their journals directly during
the session. Report progress here every 30 minutes and flag blockers as
they occur. Verify actual admissions, repairs and backlog changes before
reporting progress. Leave the quality system's own timers running.
