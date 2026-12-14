# Separately authorized recovery contract

Native owner contract for TASK-12A-15. Coordinator implementation, whole-pipeline
real-model qualification and activation remain separate programme requirements.
The structural wire contracts are in
[`qualified-recovery-v1.schema.json`](qualified-recovery-v1.schema.json).
Current owner evidence and remaining gates are recorded in
[qualified-recovery-qualification.md](qualified-recovery-qualification.md).

## Explicit references and independent authority

The optional capability `qualified_recovery_contract: qualified-recovery-v1`
advertises the command:

```text
model_runner work recover-qualified --project PATH --operation-id EXECUTE_OP \
  --recovery-request CLAIM.json --format json
```

The bounded 64 KiB claim contains exactly `schema_version: 1`,
`kind: qualified-recovery-claim-v1` and ten references: `execution_operation`,
`integration_operation`, `recovery_operation`, `preimage_sha256`, `failure_id`,
`failure_sha256`, `coordinator_policy`, `lease_resource`, `lease_owner` and
quoted decimal `fence`. The three operations must be distinct. The command's
operation must match the original execution. Duplicate, extended, malformed or
unsupported claims are refused. Decoding a claim grants no mutation authority.

The native engine resolves the actual original integration authorization,
immutable integration outcome, candidate, retained original files, task revision,
generation, workspace and invocation. The complete current source inventory
and affected permission bits must match that exact applied candidate. A reopened
task, unrelated source edit, substituted preimage or missing original evidence
refuses new restoration.

The pinned verifier configured for qualified integration receives a separately
named action through the existing bounded native harness:

```text
PROGRAM authorize-recovery --database STORE --request REQUEST.json --format json
```

The coordinator must independently resolve the exact failed post-integration
verification, its source and evidence digest, a separate explicit recovery grant,
current policy and the live fenced lease. An integration grant cannot authorize
recovery. Native caller references never substitute for these independent facts.
The verifier must check current authority even when returning a retained reply.
It must not reopen the native project held by its caller.

The request has exactly four members: `schema_version: 1`,
`kind: qualified-recovery-request-v1`, `request_sha256` and `binding`. The binding
contains 24 string members specified by the schema, including the complete
canonical original integration request and its SHA-256, the original public
integration outcome SHA-256, original integrated source identity, exact failure
references, original execution tuple and current native configuration identity.
The original source identity comes from the immutable integration outcome.

The request digest uses two unsigned 64-bit big-endian byte-length frames:
`qualified-recovery-request-v1`, then the canonical `Records.Serialize` binding.
Its native header is `model_runner.qualified-recovery-request`, version 1,
entity equal to the recovery operation and revision 1. This domain is separate
from integration; its original integration digest remains unchanged.
The embedded original integration request may be historical version one or
source-bound version two. Its original record version, bytes and digest remain
unchanged; historical decoding grants no fresh integration authority.

The strict eight-member reply uses `kind: qualified-recovery-authorization-v1`
and the existing decision fields `schema_version`, `request_sha256`, `issuer`,
`decision`, `authorization_id`, `issued_at` and `expires_at`. The decision is
`authorized`. Hashes, canonical unsigned times, positive issuance, an exclusive
expiry and a maximum 300-second lifetime follow the integration contract.
The native engine checks the executable SHA-256 before and after each exchange,
retains the original reply and rechecks live authority before source changes.
Historical reads never renew its deadline or create a permit.

## Original files, failed state and physical recovery

New qualified integrations retain immutable original bytes, original absences,
sizes, hashes and full permission bits before their first source write. The
native preimage receipt binds the original integration request and complete
affected inventory. Retention uses supported native Results and filesystem
services. Older integrations without that evidence require intervention; the
engine does not guess their original contents.

Only `Framework.Qualified_Recovery.Authorize` creates an opaque recovery permit.
`Prepare` commits the native task as failed before source restoration. Completed
tasks pass through the native person's reopen policy; a forbidden transition
refuses preparation. Failed preparation never grants source-writing permission.
The failed-state receipt and task transition share a native transaction.

`Workspaces.Restore_Qualified` records a durable native plan and physical journal.
It stages original files privately, retains physical ownership witnesses, captures
current entries with atomic no-overwrite moves, and publishes only into absent
targets. Every step checks the live permit and exact mixed source inventory.
The engine preserves developer replacements, edits and deletions observed during
restoration or compensation. Uncertain ownership retains the journal and captured
entries for intervention. Generic kept-copy restoration and boolean settlement
cannot bypass this qualified recovery path.

The final complete restoration and native undo provenance commit together in an
immutable native integration report. Source restoration leaves remediation
verification failed. It does not create a passing verification receipt, restore
completion or count a successful remediation.

## Replay and interruption

The exact 25-member outcome binds the caller references, original integration
outcome, native execution tuple, independent authorization, observed resulting
source and `restoration_state`. The latter is `restored`, `aborted` or
`intervention_required`. Both `native_preparation_state` and
`remediation_verification_state` are `failed`, describing the retained attempt.
Negative terminal outcomes return a nonzero process status.

An exact completed retry returns the original outcome bytes through a read-only
store, including while another writer holds the project. Later developer changes
and expired or revoked grants do not turn historical replay into a new mutation.
The same recovery operation with different references is refused.

A retry of a prepared operation first reconciles the native record journal and
then compensates only source entries owned by its pending physical journal.
It records an immutable negative result; it never begins a fresh restoration
under that prepared operation. A committed positive outcome permits only private
journal retirement, with no further source writes. A terminal intervention result
retains evidence and blocks further automatic compensation. Commit ambiguity
keeps physical evidence until native record-journal roll-forward resolves it.

Authority probes and deterministic race fixtures are explicitly simulated owner
tests. They are not production project, remediation or real-model safety evidence.
