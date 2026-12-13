# Candidate verification owner receipt

This is an implementation design, not a qualification result. A candidate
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

The first implementation should use a separate native SDK package with a
private report type and a validated inspection constructor. Decoding or
hashing caller-supplied JSON must never create a passing report. Qualification,
scope, protection, freshness, target, regression and downstream impact remain
separate coordinator obligations. There is no change to approvals, the native
integration guard, arithmetic, tolerances or production activation.

Owner acceptance must cover an actual independently checked workspace and
exact replay, and refuse a different candidate, task, generation, workspace,
verification identity, verification profile, changed source, changed policy,
missing checks, failed required checks and a no-check profile. State and source
preservation are required on every refusal. The package is not qualified until
the complete owner build, AUnit, coverage, documentation and release gates pass.
