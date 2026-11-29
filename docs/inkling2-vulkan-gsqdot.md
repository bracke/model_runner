# Native Vulkan packed-dot GSQ products

Status: selected after the observed decode improvement.
IQ3_S weights, Q4T and three-loop execution are preserved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 17.39 | 17.42 |
| Decode, tok/s | 3.51 | 3.54 |
| Prefill plus decode, s | 135.977 | 135.625 |
| Reported loading, s | 9.156 | 9.184 |

Observed rate differences are +0.2% prefill and
+0.9% decode. Both outputs have digest `9977ef59adbab3e1`.
This is one measured candidate pass after the existing internal warmup,
compared with the saved single-subgroup attention result. The control was
not rerun. Both use eight threads, batch 128, integer activations, context
2304, a 12 GiB device budget and a 20 GiB process scope with swap disabled.
Repacking, drafting and timeline capture are off. No confidence interval or
repeatability claim is made. Selection retains correctness-qualified observed
decode gains without a minimum percentage cutoff, provided prefill does not
regress in the measured comparison. This is not a statistical test. Existing phase accounting reports
39.844 s of feed-forward work in the control and
39.513 s in the candidate, including host and GPU work.

The optional `PACKED_DOTS` compilation reuses the GSQ reference-product source.
IQ3_S and IQ3_XXS already decode four signed grid weights into one packed word.
Instead of extracting four pairs of signed bytes and multiplying them one at
a time, the new variant uses `dotPacked4x8EXT`. Compiled SPIR-V contains a
signed packed-four-byte `OpSDot`. Integer factors, half scales, activation
layout, ordered FP32 FMA streams and the binary64 grid fold remain unchanged.
IQ4_NL and Q2_0 keep their previous arithmetic. All 166 previous SPIR-V variants
remain byte-identical; one optional variant is added. No weights are expanded
to floating point, no tensor buffer is added and no second runtime is used.

The native device must have enabled integer-dot capability before attempting
the new module and pipeline. A failed optional attempt releases its module
before building the original scalar variant. Both use the existing GSQ handles,
dispatch layout and engine cleanup. Devices without the capability retain the
original scalar module. Existing expert ownership, physical cache keys,
routing, attention and session semantics are unchanged.

All 81 focused registered checks passed on the final build. A diagnostic native
test compares 810 result values across IQ4_NL/Q2_0/IQ3_S/IQ3_XXS, counts 1..9,
against independent fixtures and untouched output guards. GDB selects the
unchanged scalar module after the ordinary reference pipeline is created;
every result bit matches the packed-dot variant. A second debugger run returns
an allocation error from just the optional GSQ pipeline-creation call. Execution
releases that attempted module, creates the scalar pipeline and returns the
same 810 result bits. These are debugger controls on the same GPU, not claims
of a second hardware test or actual memory exhaustion.

The original grid fixture tolerance is unchanged. Exact packed/scalar equality
is an additional comparison, not a replacement reference fixture. All 254
original fixture files and the protected CPU integer kernel are unchanged.
Release binaries have no compiler coverage/profile runtime symbols. Shader
commands, installed compiler hash, source manifests and binary hashes are
recorded. The existing build and shader writer remain in use.

The matching generation digest supplements focused checks; it is not a new
independent full-checkpoint conformance suite. Optional checkpoint tests keep
their existing environment requirements. No fresh CPU comparison, 16K/32K,
full-release or autonomous coding benchmark is claimed. CPU remains the prior
recommendation. Process RSS excludes some driver allocations on the shared
memory GPU. No driver occupancy change is claimed.

See [the evidence](inkling2-vulkan-gsqdot-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-gsqdot/).
