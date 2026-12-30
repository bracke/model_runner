# Phase 12 Ada tools

These Linux programs run independently of the application build. The tools use
GNAT 15.2.1, the sibling tomllib sources, Bubblewrap and the existing Phase 12
sandbox. Build from the Model Runner root. The command exports only executables.
Do not rebuild while the installed commands are running.

```sh
set -eo pipefail
mkdir -p tools/phase12/{bin,adapter/bin,offline/bin}
tools/phase12-run sh -ec '
  mkdir /tmp/checks
  cd /tmp/checks
  cp -r "$PHASE12_SOURCE/tools/phase12/." .
  cp -r "$PHASE12_SOURCE/../tomllib/src" adapter/tomllib
  for project in . adapter offline; do
    (cd "$project" && alr -n update && alr -n build) >&2
  done
  tar -cf - bin adapter/bin offline/bin
' | tar -xf - -C tools/phase12 --no-same-owner
```

## Verification

Run the following from the repository root. Each call to `phase12_run` uses a
new private temporary directory. The launcher shares the existing run lock
and checks available memory. Leave an active run alone.

```sh
bin="$PWD/tools/phase12/bin"
"$bin/phase12_run" "$bin/production_assessment" observer
"$bin/phase12_run" "$bin/production_assessment" cache
"$bin/phase12_run" "$bin/production_assessment" cache-miss
"$bin/phase12_run" "$bin/production_assessment" summary-cache
"$bin/phase12_run" "$bin/measure_cache" smoke
"$bin/phase12_run" "$bin/../offline/bin/coverage_checks"
```

The observer uses disposable service units, a Git fixture, a real compiler
probe and guest counter archives. A diagnostic about `Missing_Call` is expected.
The test fixes the invalid body, repeats compilation and links the full program.
The cache comparison checks the consumer executable and exercises damaged
members, missing members, links and interrupted publication. The Summary
collector uses the same verifier compiled into the collector. A failed
lookup discards the private AUnit copy before a clean build.

The following checks require built application and test binaries, fixtures,
resources and local models. For an instrumented build relocated under
`/tmp/tmp/model_runner`, set `GCOV_PREFIX_STRIP=5`.

```sh
tools/phase12/bin/phase12_run sh -ec '
  mkdir -p /tmp/stage/tests/obj
  cd /tmp/stage
  cp -r "$PHASE12_SOURCE/resources" .
  mkdir -p bin tests/bin
  cp "$PHASE12_SOURCE/bin/model_runner" bin/
  cp "$PHASE12_SOURCE/tests/bin/tests" tests/bin/
  cp -r "$PHASE12_SOURCE/tests/fixtures" tests/
  cd tests
  "$PHASE12_SOURCE/tools/phase12/offline/bin/terminal_checks"
  "$PHASE12_SOURCE/tools/phase12/offline/bin/model_checks" "$HOME/models"
'
```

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

The installed assessment checks the exact hashes of `tools/phase12-run`
and `tools/phase12-coverage-refresh`. Its binary invokes the collector via
Bash. The former launcher calls `tools/phase12-summary-image` for offline
guests, and the progress service uses `tools/phase12-status`. Keep these
entry points available for the existing installation until reenrollment.

For the next coordinated installation, use `quality_manager.patch` in the
Quality Manager build to invoke the collector directly. Install copies of
`phase12_run`, `coverage_refresh` and `phase12_status` at the corresponding
hyphenated paths while the cycle is stopped. Keep the guest executables
in `tools/phase12/bin`. Enroll the new binary digests through the normal
profile process before restarting. The Ada collector needs no Python helper.

Run the schedule installer from the repository root after disabling the old
automatic, prepare, integration and Improve candidate timers and waiting for
outstanding work. It checks all 19 stages and installs the content-addressed
`adapter/bin/repair_build` as `alr` only for approved repair commands. Reload
user units before enabling the cycle timer. Building and testing the tools
does not install services, update profiles or operate timers.
