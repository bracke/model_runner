# Native Inkling drafting and Vulkan bias experiment

This work extends the existing Ada generation and packed-attention paths. It
uses the pinned GSQ-RCO IQ3_S checkpoint and Q4T KV cache, with three model
loops and no weight repacking. External runtimes are reference material only.
The preceding committed CPU baseline remains recoverable from
[the baseline bundle](../artifacts/inkling2/baseline/README.md).

Results and raw-log provenance are in [the structured evidence](inkling2-ngram-vulkan-evidence.json)
and [the small recovery bundle](../artifacts/inkling2/ngram-vulkan/README.md).

## Hashed context drafting

`--draft-ngram` opts into a per-generation hash index of committed tokens.
It matches 24 tokens and chains up to 64 predictions, discarding drafts shorter
than 48. `--draft-tokens` may explicitly select 48 through 64. The bounded table
has 65,536 entries, approximately 1 MiB, and is released at generation cleanup.
It is neither shared between agents nor trained on unverified speculative
positions. Reset, truncation and close invalidate its state.

This is an implementation in the existing `Model_Runner.Lookup` package,
inspired by upstream ngram-mod. It is not byte-for-byte upstream ngram-mod:
it uses fingerprinted slots, a smaller bounded table and the runner's existing
verification and lifecycle. The full target model still verifies every draft;
sampling, grammar checks and harness permissions retain their normal roles.
The previous backward-search lookup remains available unchanged.

For the public Ada request, set `Draft_From_Context => True`,
`Draft_Ngram => True`, and `Draft_Tokens => 64`. A separate draft model,
next-token drafting and lookup-first mixing are incompatible with this mode.
The command defaults to 64 proposals when `--draft-ngram` is supplied alone.

## Measurements

The first comparison used three repository-derived, officially rendered 2K
prompts: a tool result preceding an edit, an Ada procedure edit and fresh prose.
Thinking was disabled equally for all modes. Each scenario used one priming
turn followed by one measured plain, DSpark and hashed n-gram turn. All measured
turns reused 2,047 of 2,048 prompt tokens in the same live target session.

| 2K scenario | Plain decode, tok/s | DSpark decode, tok/s | N-gram decode, tok/s |
| --- | ---: | ---: | ---: |
| Tool result | 7.044 | 9.384 | 5.624 |
| Ada edit | 7.015 | 5.643 | 7.101 |
| Fresh prose | 7.029 | 5.164 | 6.187 |

Outputs matched across all three modes in each scenario. The tool result ended
naturally after 85 tokens; the other two reached the 128-token limit. DSpark
accepted 73/91, 54/126 and 63/168 proposals respectively. N-gram drafting
accepted 3/64, made no proposals, and accepted 7/64 respectively. It remains
opt-in; these measurements do not establish a general speedup.

These are timing cases, not verified autonomous task completions. They differ
from the earlier repetitive `Hello` benchmark with perfect DSpark acceptance;
the 16.59 tok/s saved baseline is not a comparable real-code result. Each
configuration was measured once, so small differences are not statistically
established. First emitted text latency, where recorded, includes the runner's
streaming buffer and is not necessarily first-token or visible-content latency.

The benchmark tool's `--compare-drafts --turns DIR` treats each numbered file
as a full prompt. Groups of four run prime/plain/DSpark/ngram. This differs from
ordinary `--turns`, which appends each file to the preceding prompt. A separate
DSpark checkpoint is required for comparison, and `--no-bos` avoids adding a
second beginning token to already rendered conversations. Normal EOS handling
is retained. Context, memory and repacking settings must be explicit:

```sh
tests/bin/tests speed \
  --model /home/bent/models/Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf \
  --draft-model /home/bent/models/Inkling-2-Mini-dspark-Q8_0.gguf \
  --prompt-file artifacts/inkling2/obj/gsq-ngram-vulkan/corpus/tool-2k.txt \
  --turns artifacts/inkling2/obj/gsq-ngram-vulkan/coding-2k-turns \
  --compare-drafts --no-bos --draft-tokens 7 --max-tokens 128 \
  --backend cpu --threads 8 --batch-size 128 --arith int8 \
  --kv-cache q4t --repack none --context-size 2688 \
  --memory-limit 24G --no-cache --repeat-penalty 1 --budget
```

Run under the existing bounded memory scope when reproducing local results.
The benchmark always labels priming prefill separately from retained-prefix
turns; throughput of the one recomputed token is not whole-prompt throughput.

## Long-context comparison

The same Ada edit task was measured with 16,383- and 32,768-token prompts.
Each measured mode generated 128 tokens and reused all but the final prompt token.
All three modes matched in both output digest and generated-token count at each
depth. The maximum resident memory for the complete long run was 12.927 GiB,
inside the 20 GiB process scope; the engine/session limit remained 24 GiB.

| Prompt tokens | Plain decode, tok/s | DSpark decode, tok/s | N-gram decode, tok/s |
| --- | ---: | ---: | ---: |
| 16,383 | 5.572 | 5.117 | 4.850 |
| 32,768 | 4.563 | 3.986 | 4.003 |

DSpark accepted 52/77 proposals at 16K and 51/84 at 32K. N-gram drafting accepted 7/64
at each depth. For these long Ada edits, `--draft-tokens 0` was the fastest
measured choice: 8.9% above DSpark at 16K and 14.5% at 32K. This is a single
comparison per configuration, not a repeatability estimate. The tool-result
case at 2K favored DSpark, so the overall drafting defaults remain unchanged.
The new hashed mode is available explicitly, with no general speedup claim.

Initial 16K prefill measured 20.217 tok/s. At 32K the reported new-token prefill
was 15.020 tok/s for 16,432 new tokens after 16,336 logical prefix tokens. The latter
rate excludes preceding rewind work: first emitted text for that priming turn
arrived after 1,850.300 s, while new-token prefill accounted for 1,093.987 s.
See the timing-boundary explanation below; the difference is preparation,
including state reconstruction, and must not be counted as free prefix reuse.

## Vulkan experiment, not retained

The archived candidate used the existing packed-attention shader and pipeline for a
preparation dispatch, followed by a compute memory barrier and indexed bias
reads during attention. Tagged metadata explicitly owns bounded scratch after
its coefficient and sink rows. Legacy metadata retains its direct calculation.
The same float multiply/add order is preserved, and Q4T encoding is unchanged.

The experimental adapter selected this path for batches of at least eight positions. Smaller
batches retain the direct fold. Physical relative-feature tables remain shared
between logical loop visits; scratch follows existing session allocation and
cleanup. Metadata validation rejects malformed widths, strides, out-of-bounds
storage and overlap with metadata or immutable feature tables before dispatch.
Both standalone and recorded packed-attention calls follow the same contract.

Upstream reference: [compact indexed bias on Vulkan, f89a243](https://github.com/ggml-org/llama.cpp/commit/f89a243d53c741cecc2b3630e491de61f459294c).
The implementations and quantization differ; upstream hardware rates do not
predict this native runner's performance.

The candidate passed 79 focused checks, including exact equality of prepared
and direct bias results, scratch guards and malformed metadata rejection.
Both changed SPIR-V variants passed validation; unrelated shader constants
were reused byte for byte.

| Short Vulkan check | Previous path, tok/s | Candidate, tok/s |
| --- | ---: | ---: |
| Prefill | 8.64 | 8.53 |
| Decode | 1.57 | 1.57 |

This was one warmup and one measured 42-token prompt / 16-token output pass
per binary, using a 4 GiB device budget and 512 MiB expert cache. Output digest
`8764ab637537b913` matched. The decoder compiler profile was refreshed for the
changed adapter; the CPU profile and protected quantization kernel were
unchanged. The pair does not establish a persistent regression or isolate
compiler-profile effects, and it does not measure long-context GPU performance.
It provides no reason to enable the extra preparation and scratch allocation
in the selected path. All production Vulkan, adapter and generated shader
changes were restored. Candidate source, executables, profiles and raw logs
remain under `artifacts/inkling2/obj/gsq-ngram-vulkan/compact/` for inspection.

## Verification and traceability

| Requirement | Existing components changed | Focused verification |
| --- | --- | --- |
| Bounded context index with reset and cleanup | `Model_Runner.Lookup` | Hashed n-gram lifecycle, incremental learning, truncation, collisions and invalid limits |
| Speculative output remains target-controlled | `Model_Runner.Generation` | Plain versus hashed output equality on native transformer and recurrent CPU/Vulkan fixtures; actual offers required |
| Explicit request and CLI mode | Generation request, CLI options/settings, single-shot and interactive requests | Incompatible source and length validation, default 64, option forwarding and help |
| Fair retained-prefix comparison | Existing `Speed_Run` and test render/tokenize commands | Same full prompt within each mode group, native token counts, per-turn new/reused counts, output digest and length agreement |
| Preserve existing inference | Existing independent numerical and native lifecycle suites | 79 focused checks, original compiler profiles, unchanged protected quantization kernel and Inkling fixtures |
| Validate GPU proposal before selection | Existing packed-attention pipeline and native adapter | Both SPIR-V variants validated; candidate passed 79 checks and one paired timing; production changes restored |

The final retained executable has no profile-generation runtime symbols.
Compilation uses the original saved decoder/CPU profiles; inference itself has
no profile-file dependency. Full release verification is not claimed by this
focused performance work. The test rendering helper accepts file input and a
bounded 1 MiB output buffer; runtime conversation limits are unchanged.

## Prefix reconstruction and timing boundaries

The nested 16K/32K inputs share 16,336 native tokens. That shared point is
47 tokens before the end of the first prompt. Generation's default checkpoint
margin is 32 tokens. `Inkling_Replay` must reconstruct from an earlier reachable
checkpoint when the shared point precedes the saved checkpoint; it can replay
from the start when none is available. This explains a potentially long silent
preparation phase before the new-token progress observer is called. It is an
inference from the recorded prompt boundaries and existing rewind code, not a
sampled call-stack measurement.

`Outcome.Prefill_Ns` measures the subsequent new-token prefill and does not
include that preceding rewind. `first_text_ms` starts before the complete
Generate call and includes prefix preparation, tokenization and decoding up to
the first emitted text. Logical reused-token counts alone do not establish
that all of those tokens avoided computation. Repeating the same prompt and
extending an earlier source excerpt are different cache cases. The benchmark
retains the existing default checkpoint policy; no mid-run change is applied.
