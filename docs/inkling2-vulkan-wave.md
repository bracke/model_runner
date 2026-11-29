# Native single-subgroup Vulkan attention

Status: selected after the observed prefill improvement.
IQ3_S weights, Q4T and three-loop execution are preserved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | 16.98 | 17.39 |
| Decode, tok/s | 3.51 | 3.51 |
| Prefill plus decode, s | 138.869 | 135.977 |
| Reported loading, s | 9.598 | 9.156 |

Observed rate differences are +2.4% prefill and
+0.0% decode. Both outputs have digest `9977ef59adbab3e1`.
This is one measured candidate pass after the existing internal warmup,
compared with the saved fixed-head attention result. The control was not
rerun. Both use eight threads, batch 128, integer activations, context 2304,
a 12 GiB device budget and a 20 GiB process scope with swap disabled.
Repacking, drafting and timeline capture are off. No confidence interval or
repeatability claim is made. Selection requires more than 1% observed prefill
gain and lower prefill-plus-decode time; this is not a statistical test.
Inkling single-token decode uses its unchanged kernel. Existing phase
accounting reports 50.800 s of attention in the control
and 47.774 s in the candidate. These include host work as
well as GPU execution; no extra device-timeline pass was started.

The optional variant reuses the existing 128-wide relative-attention source,
but uses one full 64-lane subgroup for its 64-invocation workgroup. Each row
keeps its hardware max/add reductions. Removing unused cross-subgroup arrays
reduces declared shared workspace from 10,240 to 6,144 bytes. It adds no persistent
tensor buffer, floating weight expansion or host/device transfer. All 165
previous SPIR-V variants remain byte-identical. Baseline driver statistics
reported 10 KiB of LDS for the old variant. That was a separate untimed diagnostic;
no RADV_DEBUG setting is active during timing. Driver occupancy changes are
not claimed from source declarations.

The platform context retains the reported full-subgroup range only after
size control and full subgroups were actually enabled. The GNATdoc-documented
`Has_Full_Subgroups` query rejects widths outside the range and non-powers
of two, and returns False after close. Logical-device feature fallback keeps
its range empty. Unsupported/Windows bodies report unavailable by default.
The existing 32-lane capability query retains its behavior.

Module and pipeline creation require a full 64-lane compute subgroup to be
available. Pipeline creation explicitly chains required width 64 and sets the
full-subgroup stage flag, then clears these fields before creating unrelated
pipelines. The new pipeline is selected only for relative attention with
more than one workgroup row and 128-wide query/value heads. Failed optional
creation or unsupported capabilities retain the old kernel. Existing engine
ownership releases both the new pipeline and module.

All 81 focused registered checks passed. The retained attention test compares
278,016 values against single-row execution at counts 2/3/7/8/9/17/128,
origins 0/97 and windows 0/65, with 257 cached cells and three GQA heads. Causal
cases compare every row; noncausal cases compare the final row. The maximum
difference is 9.53674e-7 within the unchanged 1e-6 bound. Recorded and direct
batches match exactly, and target tails stay untouched. The original scalar
equation and 1,536 comparisons pass. The added platform test checks unopened
and closed capability state and invalid subgroup widths.

GDB verifies physical default 64, supported range 32..64, required 64/full flags 2
and live new module/pipeline handles. A separate debugger run simulates an
unavailable 64-lane full-subgroup capability; the new module/pipeline remain
null, the legacy pipeline is live and the same attention comparisons pass.
This is a simulated fallback on the same GPU, not a second hardware result.
The protected CPU integer kernel and 254 original fixture files are unchanged;
release binaries have no compiler coverage/profile runtime symbols.

The matching generation digest supplements focused checks; it is not a new
independent full-checkpoint conformance suite. Optional checkpoint tests keep
their existing environment requirements. No fresh CPU comparison, 16K/32K,
full-release or autonomous coding benchmark is claimed. CPU remains the prior
recommendation. Linux/RADV was tested; the other platform bodies were not
executed on their respective hosts. Process RSS excludes some driver memory
on the shared-memory GPU.

The pipeline contract follows the official Vulkan documentation for
[required subgroup size](https://docs.vulkan.org/refpages/latest/refpages/source/VkPipelineShaderStageRequiredSubgroupSizeCreateInfo.html)
and [full subgroups](https://docs.vulkan.org/spec/latest/chapters/shaders.html).
See [the evidence](inkling2-vulkan-wave-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-wave/).
