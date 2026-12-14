# Native source inventories

`Model_Runner.Framework.Candidates.Inspect_Source` captures a private `Source_Inventory` through the same bounded
selection and hashing implementation used by candidate export. `Source_Digest` on that snapshot retains the existing
`native-candidate-source-inventory-v1` domain. The original three-argument digest procedure delegates to the same
constructor; its result and selection are unchanged.

`File_Count` and `File_At` expose the complete path-sorted manifest, including hidden authored files, binary bytes,
full SHA-256 digests, byte counts and exact executable permission bits. Generated directories excluded by the native
selection remain excluded. This is the complete declared native selection, not every filesystem entry or a substitute
for another owner's source identity. Consumers must compare that selection with their required source closure.

`Inventory_Of` projects an owner-validated candidate descriptor into the same private inventory type. Obtain that
descriptor through `Candidates.Read` to rehash the actual sealed export. Retaining a descriptor or snapshot does not
establish that its files remain current. `Is_Current (Root, Inventory)` independently recaptures the complete native
selection and rejects a different digest or any capture failure. Callers must also retain and check their exact
registered project, task, execution, policy and assessment bindings.

Every failed capture clears the entire returned snapshot, including failures after partial traversal. An absent
snapshot has no digest; a successfully captured empty directory has a digest and zero files. Entry ordinals start at
one; absent snapshots and out-of-range ordinals return a structured integrity failure and an empty file entry.
Symbolic-link components, dangling links, unsafe paths, unreadable or changing files, special files and exhausted
native limits are refused by the existing owner engine. No caller-supplied manifest decoder constructs a snapshot.

These APIs inspect source facts without opening or changing a native store. They let trusted scope and protection
adapters consume complete owner evidence without duplicating its selection or hash engine. They do not establish an
AQ registered-source freshness result, task-scope acceptance, protected-resource approval or candidate qualification.
Those decisions require their separate owner checks. No lease, integration permit or production authority is created.

The focused regression covers absent and empty snapshots, exact digest compatibility, hidden and binary file bytes,
sorted entries, exact executable bits, additions, removals, same-size edits, generated-output exclusions, index bounds,
unsafe names, symbolic links, oversized files and depth limits. The existing actual candidate-export fixture also
compares every projected manifest entry against independently rehashed sealed bytes. Its coding agent is scripted;
the test is component evidence, not a real-model remediation.

## Qualification

Strict validation builds pass. Both complete normal runs and the fresh atomic suite pass all 1,234 cases with no
failed assertions or unexpected errors. The final independent release checklist passes with `--short`: 35,852
repository checks, all 8,688 short-matrix conformance sequences, fixture validation, fuzz campaigns and the checker
refusal self-test. The suite uses 243.96 CPU seconds against its unchanged 300-second bound. The Q8_0 int8 partition
8/64 also passes: 8,110 sequences, 158,272 comparisons and 256 device sequences, with no numerical failures.
The short matrix is not a renewed complete numerical sweep.

The complete independent coverage audit includes all 650 selected Linux production sources, 267 required objects
and 404 compiler records. It covers 150,163 of 166,814 executable lines (90.018%), meeting the unchanged 90% gate.
Independent per-file and emitted-line inventories reproduce both totals. Fresh full-suite counters are accepted
only after the actual successful parent exits and matching compiler headers. Earlier qualified counters survive
only when their compiler records remain byte-identical; changed records are excluded. The SDK registry correction
changes two test records and leaves all 268 root records byte-identical. No failed run contributes counters.

GNATdoc produces all 240 public pages with zero authored warnings and the same 11 generated-source warnings and
seven private-frontend diagnostics as before. The changed production source audit has the same maximum complexity
of 15 and zero findings. No SPARK unit changed and no new formal proof result is claimed.

The first release attempt correctly refused the missing library-only `Inventory_Of` registration. Adding its
explicit SDK entry passes the unchanged repository gate and the final aggregate checklist. An optional instrumented
repository run lacks the normal-directory compilation evidence required by its warning scanner; that failed run
and all its counters are excluded. Initial build, documentation and audit-input setup failures are retained
separately. No gate, tolerance, source population or permission was reduced.

These are owner SDK and component results. The actual coding agent in the candidate fixture remains scripted;
this work supplies no real-model remediation, complete seven-gate receipt or production qualification. Evidence,
compiler provenance, raw and admitted counters and the final source archive are retained privately under
`artifacts/inkling2/obj/phase12-native-source-inventory-20261214/`.
