# Phase 12 Ada tools

## Building the tools

Use compiled programs directly. Do not create or run scripts, including
temporary wrappers and inline interpreter commands. Implement new automation
in Ada 2022. The commands below are individual terminal invocations.

Use GNAT 15.2.1, the sibling tomllib checkout and Bubblewrap on Linux.
On an enrolled host, follow the service migration instructions before
replacing any executable. For a fresh build, run these two commands in
each of `tools/phase12`, `tools/phase12/adapter` and `tools/phase12/offline`,
in that order. Stop on any failure.

```text
alr -n update
alr -n build
```

Return to the Model Runner root. On a fresh checkout only, install the two
native executables at the compatibility paths used by service templates.
If either path exists, leave it in place and follow the migration procedure.

```text
ln tools/phase12/bin/phase12_run tools/phase12-run
ln tools/phase12/bin/coverage_refresh tools/phase12-coverage-refresh
```

## Verification

Run the following from the repository root. Each call to `phase12_run` uses a
new private temporary directory. The launcher shares the existing run lock
and checks available memory. Leave an active run alone.

```text
tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" observer
tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" supervised
tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" cache
tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" cache-miss
tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" summary-cache
tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/measure_cache" smoke
tools/phase12/bin/phase12_run "$PWD/tools/phase12/offline/bin/coverage_checks"
```

The observer uses disposable service units, a Git fixture, a real compiler
probe, a private repair build and guest counter archives. A diagnostic about `Missing_Call` is expected.
The test fixes the invalid body, repeats compilation and links the full program.
The supervised check rebuilds the pinned checker, stages the peer exception
in a private source copy and verifies the evidence without calling the live socket.
The cache comparison checks the consumer executable and exercises damaged
members, missing members, links and interrupted publication. The Summary
collector uses the same verifier compiled into the collector. A failed
lookup discards the private AUnit copy before a clean build.

The following checks require built application and test binaries, fixtures,
resources and local models. For an instrumented build relocated under
`/tmp/tmp/model_runner`, set `GCOV_PREFIX_STRIP=5`.

For offline tests, use an Ada staging program inside the launcher. In the
same private workspace, copy the resources, application, test executable
and fixtures into a disposable tree. Create the tests object directory.
From the staged tests directory, invoke the compiled `terminal_checks` and
`model_checks` from `tools/phase12/offline/bin` in the source checkout.
Pass the local model directory to `model_checks`. If staging automation is
missing, implement it in Ada before running these tests.

For the software-emulated confinement tests, also copy
`tests/bin/qualification_authority_probe` into the staged tests bin directory.
Run `"$PHASE12_SOURCE/tools/phase12/bin/confinement_tests"` from the staged
tests directory. Use `--coverage` with instrumented binaries. Only validated
flat Model Runner counter files are published inside the private workspace.
The [Summary replay](../../docs/phase12-offline-verification.md) uses KVM
and a separate pinned revision. The producer receives no KVM access.

## Commands

| Program in `bin` | Use |
|---|---|
| `phase12_status [PORTFOLIO]` | Read service state, journals and the last coverage reports from the host. |
| `serial_schedule INPUT NEW_OUTPUT [RESOURCES]` | Render units under /tmp inside the launcher for review. |
| `serial_schedule INPUT` | Install units in place. Only the user's systemd directory receives the versioned repair adapter. |
| `repair_feedback` | Run from /tmp/model_runner/tests. Unverified changes trigger the full check and fuzz campaign. |
| `preserve_enrollment [MODE]` | Check installed identities and modify only disposable build copies from /tmp/improve. |
| `coverage_refresh ID SOURCE TOOLCHAIN QUALITY` | Collect coverage for projects 1 through 5. Supply the two fingerprints and the Ada Quality path. |
| `measure_cache smoke` or `measure_cache release` | Use a private measurement cache for Summary smoke or release checks. |
| `production_assessment native` | Build the owner fixture and run native correction checks for both rejection reasons. |

Project IDs are Ada Quality, Ada Quality Summary, Improve, Model Runner and
Quality Manager in that order. Enrollment modes include `--executor`,
`--qualifier`, `--corrections`, `--campaigns`, `--planners`, `--publisher`
and `--integration`. Each expects its own pinned inputs. Do not change pins
to force a match. See the [assessment plan](../../docs/phase12-production-assessment-plan.md)
for additional targets and their required inputs.

## Service migration

The assessment driver and live audit require `tools/phase12/bin/phase12_run`.
Set `launcher_sha` to its SHA-256 in each reviewed profile. For managed
coverage, set `coverage_refresh_sha` to the SHA-256 of
`tools/phase12/bin/coverage_refresh`. The driver passes the collector directly
to the launcher. Keep the coverage project and report pins unchanged unless
their inputs also change.

Build and verify the new driver and audit worker before activating their
profiles. The compatibility paths `tools/phase12-run` and
`tools/phase12-coverage-refresh` are hard links to the Ada executables.
The launcher, service probes and assessment driver share the launcher inode.
Keep that inode in place throughout a running cycle. For offline guests,
the launcher runs the compiled image builder and VM. Switch the workers and reviewed profiles together between
cycles, verify the driver with `--check PROFILE SHA256` and retain the prior
deployment for rollback.

Retain the exact launcher and collector binaries with the reviewed profiles.
A rebuild in a different directory can change both digests. If the launcher
changes, regenerate the health profiles and update the corresponding full
profile digests in the audit observer, repair enrollment, execution policy
and enrollment preservation tool before rebuilding those workers.

Run the schedule installer from the repository root after disabling the old
automatic, prepare, integration and Improve candidate timers and waiting for
outstanding work. It checks all 19 stages and installs the content-addressed
`adapter/bin/repair_build` as `alr` for repair and qualification commands. Reload
user units before enabling the cycle timer. Building and testing the tools
does not install services, update profiles or operate timers.

To update just the repair adapter on an existing installation, wait for the
ten repair and measurement units to be idle. Run the following from the root.

```text
tools/phase12/bin/serial_schedule "$HOME/.config/systemd/user" --adapters-only
systemctl --user daemon-reload
```

The installer checks all 20 command references before publishing the units.
It leaves the schedule unchanged. The progress service calls
`tools/phase12/bin/phase12_status` directly.

## Checking the shared lock

From the Model Runner root, inspect the installed files without taking the lock.

```text
stat -Lc '%d:%i %n' tools/phase12/bin/phase12_run tools/phase12-run
stat -Lc '%d:%i %n' tools/phase12/bin/coverage_refresh tools/phase12-coverage-refresh
```

When compatibility links are installed, the device and inode numbers must
match within each pair. The assessment driver probes `tools/phase12-run`
when present and otherwise probes the native launcher. Equal file hashes
alone cannot confirm that two paths share a lock. A rebuild that replaces
an executable can leave its old hard link pointing at the previous inode.
Resolve any mismatch between cycles before activating the reviewed profiles.

## Supervised checks and memory settings

Run `tools/phase12/bin/execution_memory EXECUTOR_SHA256` from the host to
validate the executor, profile, enrolled runner and seven user units.
The tool uses jq to read the pinned configuration. The optional `--install`
mode requires an inactive cycle and inactive affected units. It preserves
publication settings, replaces changed units atomically and rolls back
its own edits if the reloaded units fail verification.

Use the launcher for `build_supervised_check` and `stage_supervised_peer`.
The builder reproduces the pinned checker with the original host gnatmake
flags and verifies its digest. The staging tool expects a private copy of
`src/library/model_runner-framework-execution.adb` under /tmp/model_runner.
It checks the source, peer and service digests before changing that copy.
The exception applies only to the fixed checker in WS-000009. All other
commands retain the existing confinement rules.

`supervised_peer serve` receives a single challenge on the socket provided
by the read-only, network-isolated service. `supervised_peer verify` checks
the socket owner, mode and peer credentials, then requires an exact reply.
The peer never receives a command or path from the client. A successful
receipt grants no integration or activation authority.

The observer runs `test_execution_memory` and `test_supervised_peer`.
Neither test installs units or opens the enrolled socket. Keep the unstripped
peer executable, socket, service and receipt verifier pins in sync when
rebuilding for another toolchain. Building the tools does not deploy them.
