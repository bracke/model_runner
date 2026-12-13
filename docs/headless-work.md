# Headless Work Contract

`model_runner work` is the versioned, noninteractive adapter over the native
`Model_Runner.Framework.Work` engine. It uses the same model-backed agent,
task lifecycle, permissions, workspace isolation, verification gates,
cancellation, and recovery as interactive `/work`.

All commands require `--format json`. The current `schema_version` is `1`.
Call `model_runner work capabilities --format json` before relying on optional
operations.

## Inspection and execution

Inspect a task before dispatch and retain every returned identity:

```text
model_runner work inspect --project PATH --task TASK-001 --format json
```

Execute only with the exact inspected values:

```text
model_runner work execute --project PATH --task TASK-001 \
  --operation-id qm-execution-000001 \
  --expected-task-revision TASK-FINGERPRINT \
  --expected-project-identity PROJECT-ID \
  --expected-source-fingerprint SOURCE-FINGERPRINT \
  --execution-policy POLICY-FINGERPRINT \
  --timeout-seconds 3600 --noninteractive --format json
```

An operation ID is permanently bound to its canonical, length-framed request.
Repeating the exact request returns the recorded outcome and never starts a
second agent. Reusing the ID with different input is rejected. If a process
stops after recording `invoking` but before recording an outcome, another
execute call reports `reconciling`; it does not guess that a retry is safe.

Use `status --project PATH --operation-id ID`, `cancel` with the same options,
and `recover --project PATH`. `integrate` additionally requires
`--authorization conflict-free`; semantic-conflict acceptance is deliberately
not exposed.

## Result interpretation

`native_task_state` preserves the project-defined state and `core_state`
preserves its declared native mapping. `execution_state` is the adapter's
explicit normalized value: `not_ready`, `ready`, `executing`, `blocked`,
`awaiting_integration`, `verifying`, `completed`, `failed`, `cancelled`, or
`incompatible`. Unknown mappings are never treated as success.

`result: success` means native execution reached `verification` or `complete`.
It does not certify quality or replace independent assessment. The JSON Schema
for emitted documents is [headless-work-v1.schema.json](headless-work-v1.schema.json).

## Immutable candidate export

When capabilities advertise `candidate_contract: native-candidate-v1` and
`immutable_candidates: true`, an ended native workspace execution can be exported
without changing registered source or granting integration authority:

```text
model_runner work export-candidate --project PATH --task TASK-001 \
  --expected-project-identity PROJECT-ID --generation GENERATION \
  --workspace-id WORKSPACE-ID --invocation-id INVOCATION-ID --format json
model_runner work candidate-status --project PATH --candidate-id SHA256 --format json
```

The caller supplies every execution identity. Export requires the exact task
generation in `verification`, its unique active workspace, the completed owning
agent and invocation, and that invocation's retained context manifest. The
native records must each use the declared version-1 schema and exact entity ID;
a valid record filed under another identity or schema is refused. The
manifest must name that task, generation and workspace tree. Its original source
and configuration fingerprints remain opaque native identities; they are not Ada
Quality fingerprints. The context SHA-256 also binds the effective task content
the invocation actually received, including its retained configuration revision.
The invocation SHA-256 binds its retained model, execution settings and tool
policy. The original invocation answer and rendered context must remain present,
unretired and bound to the same call; `answer_sha256` binds the answer's bytes.

The [native-candidate-v1 schema](native-candidate-v1.schema.json) describes the
response. `metadata` contains exact native provenance and `files` the complete
sorted export manifest. The selection rule uses the native repository's default
exclusions (version control, native state, dependencies, build output and native
write temporaries). Hidden authored files are included. Selected symbolic links,
special files, unsafe paths and unreadable entries fail the whole export. File
paths are unique, strictly ordered project-relative paths; `file_count` must
equal the array length. The complete file set and its executable mode bits are
checked again whenever a candidate is read. An extra selected file, missing file,
byte change or executable-mode change invalidates the candidate.

The owner persists immutable intent before copying, performs no external copy
inside a record transaction, synchronizes copied files and directory entries,
renames the private completed tree, then commits the immutable outcome. A stop
before the outcome leaves the same intent for reconciliation. Both journal
records use retained analysis results, rather than rebuildable derivation
artifacts that normal native maintenance may discard. The original intent
cannot be replaced by newer workspace bytes; a complete existing export is
rehashed before its outcome is reconciled. A committed exact replay returns the
same descriptor even after later workspace edits. Read-only `candidate-status`
requires both matching intent and outcome and rehashes the export, including
after workspace release. It never trusts a caller-supplied export directory.

Candidate identity uses SHA-256 with unsigned eight-byte big-endian byte-length
frames. Each hash frames its domain, then one canonical native record payload:

* `native-context-v1`: the invocation's retained context manifest record;
* `native-invocation-v1`: the complete ended native invocation record;
* `native-invocation-answer-v1`: the retained original answer payload bytes;
* `native-candidate-binding-v1`: a `model_runner.candidate-binding` version-1,
  entity `execution`, revision-1 record with the fourteen provenance fields in
  the schema (all metadata except `binding_sha256`, `id` and `file_count`);
* `native-candidate-export-v1`: a `model_runner.candidate-export` version-1,
  entity `candidate`, revision-1 record containing those fields,
  `binding_sha256`, `file_count`, and each `file.N.path`, `file.N.sha256`,
  `file.N.size`, `file.N.executable`, before adding the resulting `id` field.

Record encoding is the public `Framework.Records` contract: the four header
fields first, other names in byte-lexicographic order, byte-length-framed values.
File sizes, counts and executable masks use canonical unsigned decimal strings
inside records. JSON emits sizes and executable masks as integers; identities
and the metadata count remain strings. File content digests are ordinary raw-byte
SHA-256, with no text decoding or newline conversion.

Version 1 bounds the export to 10,000 files, 256 MiB per file, 1 GiB total, depth
64, 100,000 visited directory entries and a 4 MiB descriptor. Exceeding a bound is an
explicit failure and never a truncated success. It requires Linux metadata and
durability support; unavailable evidence is refused. Export receipts certify
provenance and bytes only. Independent candidate assessment, approval and
qualified integration remain separate owner contracts.

Qualified application and separately authorized source restoration use the
[qualified integration](qualified-integration.md) and
[qualified recovery](qualified-recovery.md) contracts. Each action requires its
own independently resolved authority and retains its exact native outcome.

