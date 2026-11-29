# Native Vulkan resident experts and IQ3 grid decoding

The native IQ3_S/Q4T Vulkan path improves on the 780M at the same 12 GiB device
budget. CPU remains the recommended backend on this machine. The three-loop
architecture, physical model weights and Q4T storage are unchanged.

## Measured comparison

| Same 2048-token prompt, 64 output tokens | Control | Final candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 12.60 | 12.60 |
| Decode, tok/s | 2.36 | 3.35 |
| Complete measured wall time, s | 189.661 | 181.634 |
| Model loading, s | 4.499 | 13.704 |
| Loading plus measured work, s | 194.160 | 195.338 |

The single-sample changes are +0.0% prefill and
+41.9% decode. Both produced digest `9977ef59adbab3e1`.
Each final comparison used one internal warmup and one measured pass, with
timeline capture disabled. These are not confidence intervals. Both use eight
threads, batch 128, integer activations, no repacking, no drafting, a 2304-token
context, a 12 GiB device budget, and the existing 20 GiB scope with swap disabled.
The benchmark's wall time excludes model loading. Admission of individual
expert views increases startup work. Including loading, this single short-output
invocation is slightly slower; the retained improvement benefits persistent
loaded-model sessions. The disk-cache contribution to loading is not isolated.

## Implementation

The loader now retains physical expert slices using `Hold_Expert`, handling
separate and fused gate/up tensors. The existing matrix cache looks up exact
keys and dimensions; a resident whole stack did not satisfy those slice
lookups. Physical ownership remains separate from logical visits.

Decode and common ordered expert routes use the existing reference SiTU/MoE
sequence, guarded by arithmetic roles, residency, adapters, observers and device
capabilities. Ordinary prompt batches retain their previous product path; a
split model retains CPU expert prefill. Device-run counters include these fully
held expert sequences even when the adaptive-cache reserve and admissions are
zero. Incomplete residency retains the existing fallback behavior.

The GSQ shader decodes one grid entry per aligned group of four weights.
Packed two's-complement signs are byte-exact because every grid magnitude is
nonzero. Integer products, original FP32 FMA streams and the binary64 final
fold remain unchanged. This requires no new device capability. The other 161
SPIR-V variants are byte-identical.

The first prototype moved ordinary prefill into resident grouped GPU expert
sequences. Its 42-token diagnostic changed prefill 10.38→7.17 tok/s and
decode 3.60→3.84 tok/s. That prefill policy is rejected. Its timeline option also
triggered the tool's automatic no-timeline verification; the long comparison
omits that option and its extra campaign.

## Verification and limits

All 80 focused registered AUnit checks passed, including native GPU fixtures and
legacy model/backend checks. The extended test requires actual GPU aggregation
and CPU-exact tiny-model logits for batched and single-token execution with no
adaptive reserve. Existing independent fixture tolerances are unchanged. The
packed-sign check covers 393,216 quad cases and 1,572,864 weights. All 254 original
Inkling fixture files and the protected CPU integer-kernel source are unchanged.
The production binaries have no profile-generation runtime symbols; PGO is off.
Optional external-checkpoint tests require their existing environment settings;
this does not claim a new independent full-checkpoint conformance or release run.

The process RSS and driver/device budgets measure different things and should
not be added as a physical RAM total. No weights are duplicated by logical
loop visits, no floating weight expansion is introduced, and no external model
runtime is used. The prior CPU performance result belongs to an earlier build;
CPU was not timed again for this GPU-only implementation.

See the [machine-readable evidence](inkling2-vulkan-resident-evidence.json),
[patch and raw logs](../artifacts/inkling2/vulkan-resident/) and the archived
commands, source manifests and binary hashes for reproduction.
