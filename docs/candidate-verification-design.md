# Candidate verification owner receipt

This describes the implemented native owner receipt. A candidate
export establishes native provenance and complete sealed bytes. It does not
establish that an independent verification profile passed on those bytes.

The native owner needs a typed candidate-specific receipt. Its inspection
must require an exclusively opened native store, an owner-validated candidate
descriptor and the exact expected verification identity. It must recheck the
active execution and complete candidate/workspace inventory before and after
inspection. The verification must be the current one retained by that exact
task generation, refer to the same workspace and source revision, and retain
the exact applicable profile definition and independent command results.

Missing, unreadable, stale, failed, incomplete, unbounded, substituted or
source-changing verification must refuse without creating a receipt. A model
completion report, an export, an awaiting-integration state, an older passing
verification or an optional warning cannot replace a required check. The
receipt must preserve complete owner evidence identities and SHA-256 bindings.

Workspace verification records must capture the full native source-inventory
SHA-256 before and after the checks. Inspection requires both to equal the
current sealed candidate's complete inventory. Existing graph fingerprints
keep their existing identity role. Hashing an old verification record cannot
upgrade its original source binding. Workspace reuse therefore requires the
retained before/after hashes and a fresh matching inventory; legacy records
must run the checks again. An unavailable inventory leaves candidate
inspection unresolved and does not create passing evidence.

Registered-source applicability remains unchanged. Existing
`Verification.Applicable` deliberately classifies workspace verification as
`Workspace_Only`; `Is_Current` therefore cannot be used to pass registered
source before integration. A candidate inspection must validate that separate
scope explicitly and must not convert workspace evidence into registered
verification or native integration authority.

The implementation uses a separate native SDK package with a
private report type and a validated inspection constructor. Decoding or
hashing caller-supplied JSON must never create a passing report. Qualification,
scope, protection, freshness, target, regression and downstream impact remain
separate coordinator obligations. There is no change to approvals, the native
integration guard, arithmetic, tolerances or production activation.

Owner acceptance must cover an actual independently checked workspace and
exact replay, and refuse a different candidate, task, generation, workspace,
verification identity, verification profile, changed source, changed policy,
missing checks, failed required checks and a no-check profile. State and source
preservation are required on every refusal. The owner qualification below records the completed build, AUnit, coverage,
documentation and release gates.

## Owner qualification

Strict validation builds and the complete canonical normal suite pass all
1,232 cases, with zero failed assertions or unexpected errors. The fresh atomic
suite passed all 1,231 cases before the additive test extension; the new
instrumented regression also passes. That regression checks optional-only and
warning-only profiles, retaining the specific refusal, empty receipt and exact
native-state and source preservation. Its two scenarios both execute the
previously uncovered required-check refusal.

Only the test unit and test binder were rebuilt for that extension. All 650
selected production sources and their compiler notes remain byte-identical;
old counters for the rebuilt test objects are excluded. The independent Ada
audit accounts for all 650 selected Linux production
sources, 267 required production objects and 404 compiler records. It covers
150,096 of 166,771 executable lines and meets the unchanged 90% requirement.
The complete per-file and emitted-line inventories independently reproduce
those counts. Only successful current-build campaign counters are admitted;
failed and interrupted attempts remain separate.

The full canonical release checklist passes, including strict builds, the
complete AUnit suite, repository checks, default F32 conformance, fixture
validation, both fuzz campaigns and the aggregate refusal self-test. Separate
current-build acceptance covers actual optional native Vulkan execution,
full-format conformance partition 2/64, public source and help boundaries,
and normal/instrumented save/load inference with the configured real model.
These inference results establish execution and session parity.

All 240 selected public API documentation pages are present with no authored
warnings. The documentation tool retains its existing generated-source and
private-frontend diagnostics. The selected-source audit introduces no new
complexity, file-size, line-length or broad-handler finding. No SPARK unit
changed and no new formal proof result is claimed.

Qualification logs, exact source and compiler provenance, counter admissions,
complete line inventories and the final documentation-bound coverage envelope
are retained under
`artifacts/inkling2/obj/phase12-a16-20261213/candidate-verification-qualification/`.
The compilation-source archive predates this final qualification prose and
retains that distinction.

The owner test uses a simulated coding agent and actual independent native
verification processes. It does not qualify a real-model remediation, the
coordinator's seven independent gates, integration, recovery or production
activation. Those programme requirements and numerical finding
`P12-A16-NUM-001` remain open. Arithmetic and numerical tolerances are unchanged.
