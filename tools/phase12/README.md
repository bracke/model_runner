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

The baseline change tests build the backlog, both planners and the
qualification owner. They exercise campaign and programme audit states,
including changed sources outside the approved archive list. They do
not modify enrolled projects or install services.

    tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" baseline-change

The `baseline-backlog` target repeats those checks and exports only the
stripped backlog reader. Redirect stdout to a new private file, compare
the SHA-256 with stderr and preview with `--preview` under the coordinator
lock. Check that the selected projects match the pending work before
switching the preparation and dispatch capture paths between cycles.
The preview leaves the durable and runtime queues untouched.

### Confined receipt recovery

The `receipt-owner` target verifies both installed profiles and their
existing owner executables, builds a receipt-only owner in the private
filesystem, runs the repair tests and checks refusal of ordinary
qualification and credential arguments. The normal owner rejects
receipt-only commands. When stdout is a regular file, the target exports
the inspected executable there and prints its SHA-256 on stderr. Use a
new private file for this purpose. Neither target installs a service.

    tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" receipt-owner

The `confined-recheck` target builds `qm_confined_recheck` against a
private copy of the framework. Its execution policy requires Bubblewrap,
a read-only project, a private 6 GiB temporary filesystem, network
isolation and masked operator and SSH directories. Only the enrolled
commands and their version probes are permitted. The target runs
classification and refusal tests. Supply the enrolled project root and
candidate digest to inspect a current failure read-only before export.

    tools/phase12-run "$PWD/tools/phase12/bin/production_assessment" confined-recheck "$root" "$candidate" > tools/phase12/bin/confined.candidate

Use a new private output file and compare its SHA-256 with stderr after a
successful exit. The export is limited to 64 MiB. The worker's
`--inspect ROOT CANDIDATE` mode derives the task and workspace from the
sealed descriptor and reads the current verification from the task. It
requires matching generation, workspace inventory, profile, failure
result and executable digest. Both checks accept a complete Bubblewrap
namespace refusal. The audit can also recover a missing HOME exception
from the pinned checker, provided the failed environment omitted HOME.
The tests reject mixed diagnostics and mismatched native evidence.

Install `quality-manager-audit-receipts.service` in the user service
directory and `85-confined-receipts.conf` in the audit qualifier's
drop-in directory. Keep the receipt owner separate from the signing
service. It waits for the workspace before acquiring the coordinator
lock. This leaves the coordinator available during scratch builds.
The checker creates its own Bubblewrap sandbox. Nesting it inside the
qualifier's Bubblewrap instance can fail before the checker starts.
The qualifier waits for the receipt service and reads the new evidence.
Neither unit starts a timer. The five-argument
`qm_full_recheck` remains dedicated to collecting complete build logs.
The confined worker supplies the enrolled HOME only for audit verification.
A live recheck requires serial execution under the coordinator lock,
a current candidate lease and, for Summary, a signed low-risk grant.
The worker validates the active candidate under the exclusive store lock
before and after the profile. It preserves the original failure and refuses
a replay against a passing receipt. Qualification and integration remain
separate. Historical retirement approvals stay bound to their original
subjects.

The `native-verification` target builds the independent candidate checker
against the current framework, strips it and runs the native evidence and
inventory component tests on the disposable fixture. Redirect stdout to
a new private file. The target exports only the tested checker, bounded
to 64 MiB, and prints its SHA-256 on stderr. It does not update the live
checker enrollment or issue a qualification.

Build the current driver in `tools/phase12` with
`alr -n exec -- gprbuild -p -P automation_review.gpr production_assessment.adb -o production_assessment_receipts`.
From the repository root run
`tools/phase12-run "$PWD/tools/phase12/bin/production_assessment_receipts" inspect-dependencies "$root1" "$root2"`
with one or more absolute project roots to check production inventories
read-only. The diagnostic runs Ada Quality's dependency inventory tests
before timing two independent inventory inspections of the whole batch.
It reports dependency counts on success and rejects the batch if any
root is unavailable or changes. Test with repeated roots, then include
a missing root to check rejection.

The `inventory-regression` target builds the Ada Quality test fixtures
and runs both the dependency inventory suite and `COVERAGE_TEST`. It
checks the integrated complexity limit as well as streamed input handling.

The audit planner's `quality-manager-audit-pins.conf` drop-in runs
`sync_cached_pins` before planning. Substitute the absolute enrolled
project directory for `@ROOT@` and the installed helper for `@SYNC@`.
The helper resolves a private copy offline and accepts only changes to
Git revisions and corresponding cached paths with matching detached
checkouts. It checks both original files again before replacing the
generated lockfile. A missing checkout or other solution change stops
planning. The qualifier independently verifies the lock and sources.

Build the helper in `tools/phase12` with
`alr -n exec -- gprbuild -p -P automation_review.gpr sync_cached_pins.adb`.
Test with two full Git revisions of the same cached pin, current first.
The fixture uses the private workspace and tests stale lock recovery,
idempotence and rejection of unrelated edits.

    tools/phase12-run "$PWD/tools/phase12/bin/sync_cached_pins" "$root" --test "$current" "$previous"

Build the audit qualifier with `assessment-qualifier` so its private
native evidence adapter includes `audit_verification_environment.patch`.
The same build applies `portfolio_inventory_errors.patch` to retain
the failing root and inventory error in the journal and distinguish
reservation failures from changed inputs. Both targets require libcrypto
for OpenSSL EVP SHA-256. A startup test compares empty and chunked binary
input with GNAT.SHA256. The staged inventory and portfolio patches share
canonical source fingerprints only within a single traversal. Each
consumer still incurs its full file count and byte charges. Both passes
of each inspection start empty, as does each later freshness check.
Use `Environment=QM_AUDIT_VERIFICATION_HOME=%h` and
`LimitSTACK=64M:infinity` in the audit qualification unit. The adapter
passes PATH and the enrolled HOME only to the native evidence checker.
Keep the worker's existing environment fingerprint checks enabled. Use
the tested checker path and digest as arguments 10 and 11. The audit
qualifier accepts 13 arguments and delegates receipt recovery entirely
to the prerequisite service. The ordinary repair interface keeps its
two additional authority arguments.

For the Quality Manager installation and signed request deadline tests,
run the following from the repository root after building the tools.

    tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" installation

The installation fixture exercises stock Quality Manager. For an enrolled
single-project worker, build the private scoped requester and worker together.
The `scoped-worker` target applies the deployment patches, tests that both
inspection fingerprints agree, and exports only the tested executable
(64 MiB maximum). Redirect to a new private file. Check the exit status and
compare the reported SHA-256 with the saved file before planning installation.

    tools/phase12/bin/phase12_run "$PWD/tools/phase12/bin/production_assessment" scoped-worker > worker.candidate
    sha256sum worker.candidate

Use the signed installation and synchronized profile switch described in
`tools/automatic_integration/backlog.md`. A stock worker uses portfolio
inspection and cannot verify an enrolled single-project request.

The `audit-publisher` target uses the same bounded export procedure. It
checks the enrolled publisher and companion with `preserve_enrollment
--publisher` before compiling the private copy. It requires the authorized
publication and deployment inspection tests, the publisher self-test and
repair scope tests to pass. Use only a verified output for the audit
publication service. Leave other integration services on their own pins.

Use `repair-executor` for the live execution worker. This target verifies
the enrolled executor inputs with `preserve_enrollment --executor` and runs
the same isolated tests, including probe budget boundaries. The publisher
and executor use different release profiles and must be exported separately.
The executor stops memory resampling before the shared health timestamp
expires. It reserves a resource sampling interval for dispatch, capped at
half the health lifetime. If the observations are already too old, it
collects fresh readings under the original grant. The self-test checks
the handoff boundary, expired readings and a future observation time.
After binding queued work, the live executor checks the supervisor and
coordinator inboxes read-only. Pending alerts pause execution before
deployment inspection and the model probe. The later observation still
checks the inboxes independently. A pause leaves the task queued.

The live worker reads the bound project's execution lease before
deployment inspection. A future expiry defers the job to the existing
timer. Dispatch still checks the fence under supervision. A competing
claim at dispatch also leaves work queued. The staged dispatch adapter
releases its own unreserved lease only after recording a blocked, failed
or cancelled native outcome. Release checks both owner and generation
in the write transaction. Active candidates and portfolio reservations
retain their fences. The isolated `durable native dispatch` test checks
the three release cases, replay limits and competing lease rejection.

The `repair-retention` target builds the native enrollment and recheck
programs and runs the log retention tests. It does not
reconfigure any project.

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
Keep compiled entry points in `bin`. A tracked symlink anywhere in the
source tree invalidates dependency evidence. Use the compiled path directly
when configuring new services.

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
validate the executor, profile, independent repair monitor, enrolled runner
and seven user units. Both execution modes use the audit executor's pinned
health profile. A monitor built for an older production configuration can
fail before reading the service identity. Check the loaded profile path
and the executable digest together during an upgrade.
The tool uses jq to read the pinned configuration. The optional `--install`
mode requires an inactive cycle and inactive affected units. It preserves
publication settings, replaces changed units atomically and rolls back
its own edits if the reloaded units fail verification.

The checker verifies the message catalogue under the enrolled runner's
installation prefix. With `--install` it can install a missing catalogue
after verifying the runner digest and idle services. An existing file with
different contents requires review. Test from outside the checkout with
`tools/phase12-run ABSOLUTE_RUNNER_PATH --invalid-catalogue-test`.
Expect exit 2 with a diagnostic code and the rejected option.

Memory preflight uses the configured agent and reserve amounts even
before the first capacity observation. It shares the measured total for
one hour between projects using identical execution and model profiles.
Every dispatch still needs fresh health and capacity evidence. A measured
shortage leaves work queued for the timer. The executor self-test covers
expired and future estimates and the configured minimum.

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

### Verified candidate recovery

The audit qualifier compares the retained Improve working fingerprint
before renewing a verification lease. Alire lock changes can invalidate
this fingerprint even when the Ada Quality assessment still matches.
Detection preserves the candidate. Retirement requires separate authority.

For the approved working-source replacement, `archive-replacement` checks
the files listed in `audit-replacement.sha256`, round-trips the archive,
and hashes it before export. Keep the verified input list next to the ZIP
with the additional suffix `.sha256`. The retirement inspector checks both
digests from `working_replan.ads` and the live task, proof and workspace.
The restricted audit planner checks for an expired or released lease,
reuses an assessment only while its source matches, and saves a fresh
Improve task with the new working fingerprint before supersession.
When the old assessment is still current, the archive receipt requests
a new registered run before the coordinator assigns another work ID.
Remove the scoped
replanning invocation after the replacement is journaled. Ordinary planning
and publication retain their existing restrictions.

Run the compiled `production_assessment` targets through `phase12_run`.
`verified-retirement` builds the Ada helper, checks the approved replacement inventory
read-only and tests rejection of invalid input before exporting the binary.
`verified-plans` checks the enrolled planner inputs, builds restricted
planners, runs `qm_repair_tests` and verifies both reject ordinary invocation.
Both targets require a private regular output file. Compare the hashes on
standard error with each exported executable before installation.

The private `verified-plans` build applies `fresh_replacement.patch`
to the staged Improve library and the two staged planner calls. A new
single-task revision uses the normal allocator without inheriting the
previous logical task ID. A repeated fingerprint still returns the
existing immutable revision. The planners reject a replacement that
would point back to the retired task before they change its state.
The installed Improve executable and its deployment pins are unchanged.

`archive-summary` and `archive-audit` export evidence for the approved
tasks. Verify the archive against the digest in `Verified_Replans` and
preserve it read-only before requesting retirement. None of these build
targets retires a task or grants approval.

### Assessment resumption

The `campaign-planner` build checks existing campaign planner digests,
builds the enrolled replacement, runs `qm_repair_tests` and exports the
planner to a private regular file. A blocked campaign with no candidate
can resume only with a recorded native block, an empty abandoned workspace,
a matching failed agent and invocation, unchanged source and policy, and
an available attempt under a signed grant. The coordinator records the
retry before native readmission so a later cycle can complete an interrupted
transition. Existing candidate corrections keep their own checks. Tests
reject changed files, active workspaces and mismatched failure records.

The `assessment-driver` target builds the serial assessment driver with
`archived_audit_refresh.patch`, runs its self-test and exports the bounded
executable to a new regular file. Install the matching `baseline-backlog`
reader for preparation and dispatch. Verify the reader with `--preview`
under the coordinator lock before enabling it. An archive event can
request a new assessment even when the registered source is unchanged.
For a fresh serial dispatch the driver checks the live source again after
export. If a valid fingerprint changed, it discards the unsigned request
before creating a job directory or recording the event. The next cycle
uses the current source. Coverage preparation also discards a report
if the fingerprint changed during collection, before writing evidence
or replacing the installed summary. Recovery and signed work retain their original
checks. The self-test covers changed, unchanged and missing fingerprints.
Export validation distinguishes scope fields, canonical grant mismatches
and time-window failures without logging the grant.
Before serial export, the driver lists pending supervisor and coordinator
notifications. A pending notification leaves the request unsigned and
the worker idle. The live observation still checks both inboxes after
startup to catch later arrivals. Neither check acknowledges a notification.

Run the `assessment-resumption` target with the private launcher. It
stages the current Quality Manager sources, applies the recovery and
scoped inspection patches from Model Runner's `tools/automatic_integration`
in the private copy and builds the driver, request exporter, worker and
tests together. It runs the driver self-test, production qualification
contract, deployment installation and deployment inspection tests.
The `assessment-release` target runs those checks before exporting the
three binaries to a private regular file. Use `assessment-qualifier`
and `baseline-backlog` for the two companion executables. Verify all
five digests before activating the reviewed release. No build writes to the enrolled
checkout, requests a signature or installs an executable.

The new `resume-assessment` action requires the original work ID and
generation. The driver verifies the archived original grant, an invoking
journal entry, current source, free project leases and an explicit absent
producer receipt with no run or fence. A successful lookup is required.
The worker validates the signed request and rechecks the producer binding
before recording a single-use event. The existing reservation and
assessment code executes the original operation against its stored inputs.

For a published campaign superseded after reuse of a cancelled task, the
driver checks the terminal event and archive reference. Its event digest
uses the persisted refresh marker so the same event cannot continually
trigger reassessment. Keep the matching backlog reader and qualifier
with the driver, request exporter and worker in the reviewed release.
Never replace a pinned executable in place. The private checks do not
establish that a signed production run completed.
