# Native drafting and rejected Vulkan experiment

See [the report](../../../docs/inkling2-ngram-vulkan.md) and
[structured evidence](../../../docs/inkling2-ngram-vulkan-evidence.json).

The retained feature is opt-in `--draft-ngram`: a bounded native index of
committed context, with 24-token matches and 48–64-token drafts verified by the
existing target evaluator. IQ3_S weights, Q4T cache, three loops and the previous
Vulkan implementation remain selected. The GPU preparation prototype passed
correctness checks but supplied no improvement in its short timing pair and
was restored out of production.

This bundle contains small raw logs, officially rendered timing prompts,
source/executable pins and focused qualification evidence. Checkpoints,
executables, object files and full source archives are excluded. Original
production compiler profiles are already preserved in
[the baseline bundle](../baseline/README.md). The rejected GPU candidate's full
local source archive, executables and fresh decoder profiles are retained under
`artifacts/inkling2/obj/gsq-ngram-vulkan/compact/`; its pins are copied here.

`short-*` manifests identify the 2K executable; the unprefixed manifests identify
the final long-comparison executable. The latter adds file-backed rendering,
a larger test-render buffer and benchmark progress reporting. Production
`src/` source hashes are identical between those two executables. Native
reference fixture bytes and the protected quantization kernel are unchanged.
Compiler-profile recovery has the same compiler, path and source constraints
as the baseline bundle. Inference does not need compiler-profile files.

Reproduction uses the existing `tests speed` command with `--compare-drafts`,
`--no-bos`, `--draft-tokens 7`, and the saved DSpark checkpoint. For each scenario,
create four numbered files containing the same complete saved prompt; their
order is prime/plain/DSpark/ngram. Preserve the scenario order in the evidence.
Pass the first file as `--prompt-file` and the containing directory as `--turns`.
Use context 2688 for 2K scenarios and context 33664 for the long sequence,
CPU with eight threads, batch 128, int8, Q4T, `--repack none`, a 128-token output limit,
normal EOS, `--repeat-penalty 1`, `--memory-limit 24G` and `--no-cache`.
The recorded invocations run inside a 20 GiB systemd memory scope with swap
disabled. There is one priming turn and one measured turn per mode/scenario;
priming and retained-prefix rates must be reported separately. Do not run a
build, test suite or another model workload concurrently with timing.

The corpus is repository-derived timing input, not a record of verified
completed coding tasks. Plain/speculative byte and count equality establishes
native self-consistency, not independent full-checkpoint conformance. Existing
independent numerical fixtures remain part of the focused qualification.
Single measurements do not establish a repeatability estimate. First emitted
text includes output buffering and is not necessarily first-token latency.

`methods/` preserves local orchestration recipes; they call existing native
build/test tools, never an external inference runtime. The scripts assume the
recorded workspace and baseline commit. The saved prompt bytes and hashes
are authoritative for replay. Full release verification is not claimed.
