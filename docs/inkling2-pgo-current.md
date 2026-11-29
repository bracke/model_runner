# Fresh PGO for the current native build

Profile-guided optimization is enabled in the installed executable, using new
profiles generated from the unchanged v36 decoder and CPU backend.

| Native CPU DSpark measurement | PGO off | Fresh PGO |
|---|---:|---:|
| Prefill tok/s | 25.19 | 26.58 |
| Decode tok/s | 14.79 | 15.58 |
| Proposed / accepted | 434 / 434 | 434 / 434 |
| Prompt evaluation, seconds | 81.296 | 77.050 |
| Generation, seconds | 34.621 | 32.870 |

The observed decode change is +5.34%.
The older saved PGO build measured 16.59 tok/s decode. The new result uses
exactly the preceding PGO-off CLI settings: IQ3_S target, Q8_0 DSpark, Q4T KV,
int8 arithmetic, three loops, eight workers, batch 128, context 2,688, 2,048
prompt tokens, 512 output tokens, seven proposals, no repacking or prefix cache.
Both use the existing benchmark's one warmup plus one measured pass, a 20 GiB
scope with swap disabled and the normal host-idle guard. No other build, test
or model job runs concurrently with timing. Output digest `ef944d4b056d2325`
and token counts match; proposal-count parity with PGO off is
true. The adaptive policy is unchanged.
This is one new run against a saved same-source control, not a repeatability
estimate. The repeated-text prompt is favorable to DSpark and does not establish
expected `/work` throughput.

The existing Alire/GPR policy instruments only `llama` and `backend-cpu` with
atomic profile updates. An empty campaign-specific directory receives the
96 focused regression cases and one native 2K/16 DSpark turn; that turn preserves
its independent saved digest and 14/14 acceptance. The two fresh profile files
are hashed and archived. Training throughput is excluded from speed results.
Both build phases pass `-s` to GPRbuild so compiler-switch changes trigger
recompilation. Profile-use compilation keeps missing-profile errors enabled.

The final profile-use build passes all 96 focused CPU/Vulkan, generation and
agent cases. All 1152 compiled-source and fixture hashes remain
identical to v36. The protected integer kernel is unchanged. Final compiler
flags show `-fprofile-use`, and symbol inspection confirms that the installed
production executable contains no gcov instrumentation. It needs no profile
files, Python, external executor or profiling runtime during inference.
IQ3_S weights, Q4T memory savings and all prior optimizations remain.

PGO is a build choice, not a runtime flag. The installed release is already
optimized. To rebuild the same unchanged source with the retained local profiles:

```sh
MODEL_RUNNER_PGO=use \
MODEL_RUNNER_PGO_DIR="$PWD/artifacts/inkling2/obj/pgo-current/pgo-data" \
MODEL_RUNNER_PGO_UNITS=decoder alr build --release -- -s
```

Run the command from the repository root for the production executable; the
same environment applies from `tests` when rebuilding tests, with the profile
directory kept absolute. The retained [rebuild helper](../artifacts/inkling2/pgo-current/rebuild-use.sh)
builds both through the existing tests crate. Ordinary unconfigured builds
still follow the repository's opt-in PGO policy. Keep PGO enabled for subsequent
optimization comparisons. When profiled sources change, collect fresh matching
profiles before rebuilding with `use`; do not silently turn PGO off or suppress
compiler profile-mismatch checks.

[Structured evidence](inkling2-pgo-current-evidence.json) and
[profiles, commands, hashes and logs](../artifacts/inkling2/pgo-current/)
retain this work. Model weights and executables are excluded from the portable
bundle. Previous plain-generation, `/work` and Vulkan measurements retain their
original build provenance; they were not remeasured for PGO. No full release or
new full-checkpoint independent conformance result is claimed.
