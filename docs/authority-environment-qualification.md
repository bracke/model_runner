# Independent authority environment correction

Phase 12 finding `P12-A16-AUTH-ENV-001` identifies a mismatch with the
`qualified-integration-v1` and recovery process contract. An actual native
integration refusal executed the pinned independent verifier with `PATH` and
`HOME`, although the contract requires an empty environment. The refusal did
not modify registered source or the sealed candidate.

The shared authority exchange now explicitly requests an empty environment
from `Execution.Run_Harness`. That mode ignores default, passed and added
assignments and uses `/usr/bin/env -i` with the resolved verifier and argument
vector. It refuses execution if the fixed system launcher is unavailable.
Ordinary harness calls retain their existing environment behavior. Process
bounds, cancellation, output handling and independent authorization remain in
the existing shared execution path.

The simulated authority probe now rejects every environment variable for both
integration and recovery. The existing integration/recovery case fails against
the earlier implementation and passes after the correction. A new harness
case checks that ordinary explicit assignments still work and that strict
authority mode excludes both passed and added assignments.

A genuine UUID-bound candidate was checked through the changed native CLI
against its original pinned coordinator verifier. The verifier received zero
environment variables and returned the expected missing-qualification refusal
(`MR-FRAMEWORK-0029`, exit 2). All eleven registered authored files, seventeen
sealed candidate files and the trusted verifier hash remained unchanged. This
is negative integration evidence; it does not establish a passing seven-gate
qualification or authorize integration.

Strict validation builds, the focused cases, and both complete normal and
fresh atomic-coverage suites pass (1,230 tests each). The independent Ada
coverage audit accounts for all 648 production sources, 266 required production
objects and 403 compiler records: 149,905 of 166,554 executable lines covered,
meeting the unchanged 90% requirement. Its counters come only from successful
current-build acceptance campaigns; rejected attempts remain separate.

The full canonical release checklist passes, including strict runner and test
validation, repository checks, the complete default F32 conformance matrix
(227,688 sequences, zero disagreements or refusals), fixture validation,
both fuzz campaigns and the checklist refusal self-test.
Separate current-build checks cover all seven optional native Vulkan cases,
full-format conformance partition 2/64, and deterministic save/load inference
with the configured real model. Inference checks establish execution and
session parity; they do not establish coding or remediation acceptance.

Raw logs, exact source/compiler and executable provenance, retained counter
admissions and the final documentation-bound coverage envelope are recorded in
`artifacts/inkling2/obj/phase12-a16-20261213/authority-environment-qualification/`.
The compilation-source archive predates this final qualification prose; its
manifest preserves that distinction. No SPARK unit changed and no new formal
proof result is claimed.

The selected-source audit retains exactly the earlier complexity, file-size
and broad-handler findings; it introduces no waiver or budget change. The
separate numerical finding `P12-A16-NUM-001` remains open. Production arithmetic,
numerical tolerances and model configuration are unchanged.
