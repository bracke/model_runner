# Qualified integration contract

Implemented native API and qualified headless contract for TASK-12A-13.
Coordinator adapters and the real-model safety integration gate are separate
programme tasks. This document does not authorize activation.

The native engine owns execution, immutable candidate exports, application of
files and recovery. The coordinator owns the complete independent qualification
predicate, protected-resource decisions and its integration lease. A model's own
answer, verification claim or caller-supplied JSON cannot authorize integration.

## Explicit project policy

An operator selects `work.integrate=qualified`, `work.isolation=workspace` and
`execution.confine_writes=true`. Task-kind isolation overrides cannot bypass the
project policy. Qualified work waits for independent authorization even when no
source file changed. Existing manual and automatic project policies retain their
behavior.

The resolved configuration uses the distinct `project.qualified-configuration`
schema, version 1. Older consumers must refuse its unknown schema. It requires:

| Setting | Meaning |
| --- | --- |
| `work.qualification_program` | Absolute operator-controlled verifier executable outside the project/workspace |
| `work.qualification_program_sha256` | Lowercase SHA-256 of that exact executable |
| `work.qualification_database` | Absolute existing independent authority store outside the project/workspace |
| `work.qualification_issuer` | Trusted coordinator installation identity |
| `work.qualification_timeout` | Optional canonical positive seconds, bounded to 30 seconds per exchange |

Verifier and store paths must not traverse symbolic links. The native execution
framework confines untrusted build/check writes to the workspace. A host that
cannot enforce the configured confinement refuses those commands. The native
guard checks the verifier's complete bytes before and after each exchange.

## Native API and exact identities

`Framework.Qualified_Integration.Claim` names the original execute operation, a
distinct integration operation, immutable candidate SHA-256, qualification ID
and complete evidence SHA-256, coordinator policy SHA-256, lease resource/owner
and positive unsigned 64-bit fence. These are claims to validate, not permission.

`Authorize` independently rehashes the export and active workspace, verifies
the exact completed invocation and original immutable headless intent/outcome,
and checks the original project, task revision, generation, workspace, invocation,
baseline and native execution policy against current native facts. No latest
execution, workspace or successful result is inferred.

The original headless source identity is
`Repository.Graph_Fingerprint (Repository.Now (Store))`. Its execution-policy
identity is `Records.Fingerprint_Of (Configuration_Records.Required (Store))`.
Candidate context-manifest fingerprints have their own domains and are not
substituted for either value. The candidate descriptor retains its complete
native provenance and SHA-256 file manifest separately.

Current authorization additionally captures `original_source_sha256` through
`Candidates.Inspect_Source`. It binds the complete native source selection,
each file's bytes and exact executable mask. It is separate from the opaque
headless baseline and the candidate manifest. The same complete digest must
still hold after the authority exchange and at every pre-write permit check.
The coordinator must compare it with its independently retained original-source
inventory; a recent witness does not replace this consumption-time comparison.

An exact request intent is committed before the authority process runs. No
record transaction remains open across that external work. A conflicting retry
under the same integration operation is refused. Complete authorized decisions
are retained as native results, including the lease fence. A lower fence, or the
same fence belonging to another operation on that issuer/resource, is refused.

## Qualified headless dispatch and replay

The optional capability `qualified_integration_contract: qualified-integration-v2`
advertises this owner contract. Callers submit a claim file, not an authorization:

```text
model_runner work integrate-qualified --project PATH --operation-id EXECUTE_OP \
  --integration-request CLAIM.json --format json
```

The claim has `schema_version: 1`, `kind: qualified-integration-claim-v1` and
exactly the nine claim members `execution_operation`, `integration_operation`,
`candidate_id`, `qualification_id`, `qualification_sha256`, `coordinator_policy`,
`lease_resource`, `lease_owner` and quoted decimal `fence`. Duplicate/unknown
members and unknown versions are refused before opening for native writes. The
command's execute operation must agree with the claim. Claim files are ordinary,
bounded 64 KiB reads through the supported Hostkit no-follow interface.

`CLI.Headless_Work.Integrate_Qualified` exposes the same typed operation. It uses
the native Work engine and existing file transaction journal. It does not run
broad task maintenance while opening for this operation. An ended workspace
without a retained qualified outcome requires explicit recovery; it is never
blindly applied again. TASK-12A-15 owns full reconciliation of that boundary.
Separately authorized restoration after failed post-integration verification is
specified by the [qualified recovery contract](qualified-recovery.md).

The version-one outcome retains the exact caller claim and complete native
snapshot in an append-only native result. Retries match the original complete
claim and return those original bytes, including the original post-integration
source identity. They do not recompute the snapshot or overwrite later developer
edits. This historical receipt is read-only and remains available while another
native writer holds the project; it grants no new integration authority.

The outcome includes the exact native execution tuple and integrated workspace
state even when the workspace has been released. Its `verification_state` is
`succeeded`, `failed`, `unavailable` or `unsupported`. Missing final native
verification evidence is `unavailable`; file application is never reported as
authoritative verification success. Unsupported native state is a compatibility
error. The structural claim/request/decision/outcome schema is
[`qualified-integration-v2.schema.json`](qualified-integration-v2.schema.json).
The claim, decision and outcome remain version one; the complete authority
request is version two. The version-one schema remains historical evidence.

Only `Authorize` can construct an opaque `Permit`. Decoding a claim or authority
reply cannot construct one. Both `Work.Take_In` and `Workspaces.Integrate` enforce
the permit. They refuse conflict overrides in qualified mode. The lower file
application path selects bytes from the sealed candidate export and keeps the
native workspace baseline and existing integration journal. It rechecks authority
and native facts after the durable file journal and before the first write.
Refusal there rolls back the native journal and writes no candidate bytes.

## Authority process protocol

The native framework invokes the fixed verifier through its existing bounded
`Execution.Run_Harness` direct-argument service:

```text
PROGRAM authorize-integration --database STORE --request REQUEST.json --format json
```

The process receives an empty inherited environment. It must not recursively open
the exclusively held native project. It checks coordinator-owned evidence,
permissions, revocations and the live fenced lease through supported coordinator
APIs. Native-owned current facts have already been checked by the native guard.
The verifier must check live grants and lease ownership before returning even an
idempotently cached decision. A revoked grant must never replay as authorized.

The request is an object with exactly `schema_version: 2`,
`kind: "qualified-integration-request-v2"`, `request_sha256` and `binding`.
Binding members are strings: `project`, `project_directory`, `task`,
`task_revision`, `baseline`, `execution_policy`, `generation`, `workspace`,
`workspace_directory`, `invocation`, `execution_operation`,
`integration_operation`, `candidate`, `qualification`, `qualification_sha256`,
`coordinator_policy`, `lease_resource`, `lease_owner`, `fence`, `issuer` and
`verifier_sha256`, plus the lowercase 64-character `original_source_sha256`.

The request digest is SHA-256 over two length-framed byte strings: the domain
`qualified-integration-request-v2`, then the canonical native record serialization
of the binding. Each frame has an unsigned 64-bit big-endian byte length followed
by exactly those bytes. The record header is
`model_runner.qualified-integration-request`, version 2, entity equal to the
integration operation and revision 1. Its non-header fields are the binding
members above, sorted and serialized by `Framework.Records`.

Historical version-one request bytes and digests remain readable for exact
recovery provenance. They are never upgraded, backfilled or used to construct a
current permit. A retry conflicting with a retained intent remains refused;
upgrading the SDK does not renew an old decision or replace its source binding.

A successful process exits zero and writes one strict JSON object with exactly
eight members:

```json
{
  "schema_version": 1,
  "kind": "qualified-integration-authorization-v1",
  "request_sha256": "EXACT_REQUEST_SHA256",
  "issuer": "CONFIGURED_ISSUER",
  "decision": "authorized",
  "authorization_id": "INDEPENDENT_AUTHORIZATION_SHA256",
  "issued_at": "UTC_UNIX_SECONDS",
  "expires_at": "EXCLUSIVE_UTC_UNIX_SECONDS"
}
```

SHA-256 strings contain exactly 64 lowercase hexadecimal characters. Times are
canonical decimal strings representing unsigned 64-bit seconds. Issuance must
be positive and no later than the native clock; expiry is exclusive, later than
issuance and no more than 300 seconds after it. The native reply limit is 16 KiB.
Duplicate/extra/missing members, wrong types, unsupported versions, mismatched
bindings, expired replies, timeout, cancellation and nonzero process exit refuse
integration. Exact authorization replay must preserve the original reply bytes.

Every pre-write permit check calls the pinned authority again and compares its
live confirmation with the retained decision, then rechecks native facts and
time. A retained permit does not override a revoked grant or a lost lease.

## Verification scope

The Ada `qualification_authority_probe` is an explicitly simulated test service.
It exercises native process, authority, replay, revocation, timeout and failure
boundaries; it does not produce real coordinator qualification evidence. The
required actual coordinator adapters and real-model end-to-end gate remain
separate programme dependencies. Full owner coverage and release qualification
must be retained before claiming TASK-12A-13 complete.
