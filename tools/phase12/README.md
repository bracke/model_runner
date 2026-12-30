# Phase 12 Ada tools

The three programs in `offline` replace the model and terminal Python checks
and the coverage group shell test. Use the existing Linux launcher from the
repository root. It provides a private temporary directory and a read-only
checkout. Wait for any active run to finish.

## Verification

The following example assumes built application and test binaries, the
sibling tomllib checkout and local model files in `$HOME/models`. For the
coverage group guard and automation tests alone, stop after `coverage_checks`.

```sh
tools/phase12-run sh -ec '
  cp -r "$PHASE12_SOURCE/tools/phase12" /tmp/checks
  cd /tmp/checks
  alr -n update
  alr -n build
  bin/check_candidates
  (cd adapter && cp -r "$PHASE12_SOURCE/../tomllib/src" tomllib && alr -n update && alr -n build && bin/check_repair)
  cd offline
  alr -n update
  alr -n build
  cd /tmp
  /tmp/checks/offline/bin/coverage_checks
  mkdir -p /tmp/stage/tests/obj
  cd /tmp/stage
  cp -r "$PHASE12_SOURCE/resources" .
  mkdir -p bin tests/bin
  cp "$PHASE12_SOURCE/bin/model_runner" bin/
  cp "$PHASE12_SOURCE/tests/bin/tests" tests/bin/
  cp -r "$PHASE12_SOURCE/tests/fixtures" tests/
  cd tests
  /tmp/checks/offline/bin/terminal_checks
  /tmp/checks/offline/bin/model_checks "$HOME/models"
'
```

The terminal check drives interactive setup and work selection through a
pseudo-terminal. The model check accepts a model directory as its only
argument. Each comparison marks its counter directory only after success.
For coverage builds relocated under `/tmp/tmp/model_runner`, set
`GCOV_PREFIX_STRIP=5` before running the comparisons.

## Automation under review

The other programs build separately from the application. Keep the existing
launcher, automation scripts and service configuration in use.

| Area | Scope of the Ada implementation |
|---|---|
| Schedule | Renders units and checks ordering, recovery and invalid drivers. Installation stays with the current installer. |
| Repair feedback and status | Tests use plan comparisons and simulated service output. Live execution is unverified. |
| Repair adapter | Tests private staging. Compiler impact reporting, early compilation and PATH setup remain in the wrapper. |
| Coverage refresh | Supports Model Runner project 4 only. Use the existing collector for other projects. |
| Launcher and confinement | Ordinary scratch jobs only. Guest requests fail closed in the Ada launcher. Guest boot and coverage import are unverified. |
| Enrollment and correction | Require private enrolled artifacts and owner fixtures. End-to-end operation is unverified. |
| Production assessment | The observer and cache still require Python. |
