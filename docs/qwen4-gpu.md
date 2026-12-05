# Qwen4 on the GPU: measured, then prompts built (2026-12-05)

Question: can a device path for Qwen4-35B-A3B (`qwen4exp`, UD-IQ3_XXS, two
shards, 28.7 GB: 17.2 GB model + 11.5 GB PLE n-gram table) beat the CPU
evaluator on the Radeon 780M? Source at a871748a, release build;
8 threads; load 1.5 to 3 at the start of each run.

## 1. llama.cpp on the 780M (build 1579b0254, Vulkan)

1. `-ngl 99` alone, `-ncmoe N` and `-ot exps=CPU` all fail at load ("Not
   enough memory for command submission", DeviceLost): the CPU-side expert
   stacks go to the pinned `Vulkan_Host` buffer type (13.8 GB of GTT on top
   of the device buffers). `--no-host 1 -lm mmap` keeps them in mapped
   memory and loads.
2. Results (`-t 8 -p 512 -n 128`, `--no-host 1 -lm mmap`):

   | experts on CPU (`-ncmoe`) | device buffer | pp512 | tg128 |
   |---|---:|---:|---:|
   | 41 (all), op offload on | 2.1 GB | 174.9 | 10.33 |
   | 41, `-nopo 1` | 2.1 GB | 148.1 | 10.69 |
   | 20 | 9.5 GB | 153 (noisy, +-19) | 13.20 |
   | 10 | 12.6 GB | 188-204 (+-30) | 13.4-14.0 |
   | 6 | 13.8 GB | 211.6 | 14.83 |
   | 6, pp2048 | 13.8 GB | 217.6 | - |

3. The PLE table (IQ4_NL, 11.0 GiB) always stays in CPU memory.

## 2. Our CPU path, same session

1. 535-token prompt: 109.9 tok/s, generation 13.27 plain (MTP drafting
   14.7-16.1 per a871748a). 2,196-token prompt: 96.6 tok/s.
2. So llama.cpp's best GPU split is 1.9x (512) to 2.25x (2K) ours on
   prompts, and 1.1x on plain generation (below our drafted figure).
   Generation does not justify device work; prompts do in principle.

## 3. The cheapest path, prototyped and measured: a loss

Prototype (reverted): the CPU evaluator's batched dense products
(`Run`/`Run_Group` for batches of 64 or more positions: HC down/up,
`attn_qkv_gate`, `ssm_beta_alpha`, `ssm_out`, attention projections,
indexer, PLE key/value) sent to `Backend.Device.Dispatch_Batch`, weights
held on the device (2.6 GB), experts and everything else on the CPU.

1. Prompt 109.9 -> 94 tok/s (63 and 54 with the clock keeper held per
   call; the keeper's spinning core costs the CPU pool).
2. Per product at 512 positions (GPU time from `--device-timeline`; CPU
   wall of the same call):

   | product | GPU kernel | device call wall | CPU |
   |---|---:|---:|---:|
   | qkv_gate 12288x2048 Q6_K | 8.5 ms | 15-22 ms | 13.6 ms |
   | hc down 260x8192 Q8_0 | 6.1 ms | 6.7-8.7 ms | 2.5 ms |
   | hc up 8192x256 Q8_0 | 1.0 ms | 5.7-7.3 ms | 2.6 ms |
   | ssm_out / attn_out 2048x4096 Q8_0 | 3.0 ms | 4.0-7.2 ms | 5.0 ms |
   | attn_q 8192x2048 Q8_0 | 5.6 ms | 10.6-15.8 ms | 9.5 ms |

3. Summed over a 512-batch: GPU kernels 1.04 s against the CPU's 1.22 s
   for the same products, out of 4.9 s for the batch. Even with free
   transfers the device saves about 4% here: the CPU's tiled VNNI kernels
   run these at about 1.9 TOPS, the device's tile at about 3 TFLOPS on
   the square ones and 0.36 on the narrow HC-down shape. The calls' wall
   time is dominated by moving 4-25 MB of activations each way.
4. The CPU prompt profile (perf, 535 tokens): tiled products 45%,
   delta rule 7.6%, IQ grid expert kernels about 8%, the rest mixers,
   gates, norms, attention and the pool's waits.

## 4. Decision (before phase 1)

Not built then (section 5 is the build that followed). llama.cpp's 2x comes from keeping the activations on the
device for the whole layer (HC mixers, delta rule, attention, mixture),
with 13.8 GB of weights resident. A per-product hybrid cannot get there
(section 3), and what would is a whole-layer device port of Qwen4:

1. HC mixers (4-stream norms, low-rank down/up, sigmoid gates, combine):
   new shaders; the 260-row HC-down shape needs its own kernel too.
2. Gated delta rule and conv: the qwen3.5 device steps (Add_Conv,
   Add_Rule) may fit after checking Qwen4's head order.
3. Full attention with gate; QSA indexer and pool selection past 2,051
   positions: new.
4. Mixture: the split path's streamed stacks (two copiers, 2,048-position
   batches) for the 14.6 GB of experts, since they cannot be resident
   beside the CPU's mapped copy (30 GB box, generation stays on the CPU);
   IQ3_XXS/IQ3_S/IQ4_XS listed kernels.
5. PLE (layer 1) on the CPU with a hand-over, and handing the caches,
   delta-rule and conv states and indexer pools back to the CPU for
   generation and MTP drafting.

Estimate: one to two weeks, for prompts only (generation stays on the
CPU), ceiling about 2x on prompts if it matched llama.cpp. Worth doing only
if Qwen4 prompt time becomes the bottleneck (long `/work` contexts); then
start from the split model's prompt path (memory: CPU/GPU split for big
MoE, Mixture prompt batch).

## 5. Phase 1 built: prompts on the device, a layer a submission

Opt-in: `--backend device` (and `tests perplexity|speed --backend device`)
prepares Qwen4 as the processor's model (weights read where the shards are
mapped; tokens, MTP drafting and everything past 2,051 positions stay on
the CPU) and sets `Model.Qwen4_Device`. A batch of 64 or more positions
inside the dense reach (position + count <= 2,051), not a check round,
goes to the device; the batch body hands the device up to 2,048 positions
a call (`Qwen4_Device_Most`). The CPU path and the default are unchanged.

1. One sequence a layer (`Backend.Device.Qwen4_Layer`,
   model_runner-backend-device-qwen4_layer.adb): 34 steps a linear layer,
   37 an attention layer, the 4x2048 residual carried from layer to layer
   on the device (`Carry_In/Carry_Out`) and brought home only around the
   PLE layer.
2. New step kind `Add_Qwen4` (shader src/shaders/qwen4.comp, modes
   Stream_Norm, Lower, Average, Combine): the HC mixer's grouped norm with
   per-stream gains, silu(0.25 t) of the low rank, the sigmoid-gated mean
   over streams, the combine with 2*sigmoid(0.25 inject). The 260- and
   8192-row HC products, qkv, z/alpha/beta (row ranges of the fused
   tensors), ssm_out, attention projections, router (f32), shared expert go
   to the existing tile products.
3. GDN: the existing conv and rule steps (`Add_Conv`, `Add_Rule`,
   rule_held.comp for head 128) with a new `Linear_Shape.Sigmoid_Gate`
   (push word 9; Qwen4 gates by sigmoid(z), qwen3.5 by silu(z)); a ring of
   one slot in the state room, table at 0. Tap-major conv taps and the
   rule's numbers are made at load (vector roles `Qwen4_Device_Taps`,
   `Qwen4_Device_Numbers`); they must be model-lifetime: keyed by address,
   per-session packs were re-allocated at addresses an earlier session's
   different pack had, and the device served stale weights (perplexity
   100 instead of 9 on the fourth chunk).
4. Attention: q/gate picked apart, `Add_Heads` (norm + NeoX rope on 64,
   host table), keys+values placed in a device cache (per layer 2,052
   cells), causal attention, sigmoid gate (combination 6), output.
5. Mixture: router, route (softmax, top 8, renormalized), invert, listed
   gate/up/down over the IQ3_XXS/IQ3_S/IQ4_XS/Q4_K stacks, mix; shared
   expert scaled by sigmoid of its row (combination 7), joined. Expert
   stacks are streamed, not resident: the next layer's stacks are
   prefetched (two copiers) while a layer runs.
6. PLE stays on the CPU (`Hash_Embed` between layer 0 and 1). Its row
   gather now runs on the worker pool and the 11 GB table is marked
   scattered (MADV_RANDOM): with the device's copies running, readahead on
   a 4 KB row read 128 KB and a 512-position gather took 2.5 s.
7. State hand-over, each call: conv memories, delta states (the session's
   slot) and every earlier position's K/V go over first; the conv
   memories, delta states and the batch's K/V come back last. Each
   attention layer hands back its mixed input and the CPU makes the QSA
   indexer's raw keys and pools from it exactly as `Attend` does. A refusal
   of the first layer leaves the session untouched and the CPU reads the
   batch.

Validation (int8 CPU arithmetic as reference):

| check | device prompts | CPU |
|---|---:|---:|
| perplexity 16 x 256 | 9.3885 | 9.3835 |
| perplexity 2 x 2,048 (512-position calls, K/V and states carried) | 7.0030 | 7.0538 |
| perplexity 4 x 256 | 8.9704 | 9.0464 |

Greedy continuation of a device-read 582-token prompt is coherent and
follows the CPU's text for ~20 tokens. Tiny-fixture test "a tiny qwen4exp's
prompt read on the device ..." (64-position prompt on the device, then
three tokens on the CPU, within 2% of all-CPU; catches a silu gate).
Inkling 2 Mini output unchanged (4258225072ef5671). Full suite 1,100/1,103:
the two interrupt tests fail only under setsid/systemd-run and pass run
directly; the release gate's warning failed on a style warning since fixed.

Speed (release, 8 threads, int8, warm: median of 3 CPU / 5 device runs,
three alternated rounds, load 4.9-8.3 from other sessions):

| prompt | CPU | device | llama.cpp split (sec. 1) |
|---|---:|---:|---:|
| 582 tokens | 100.8-105.1 | 222.0-224.8 | 211.6 (pp512) |
| 2,218 tokens | 86.0-90.0 | 209.4-212.5 | 217.6 (pp2048) |

The 2,218-token prompt is 2,048 positions on the device (6.9 s, ~297
tok/s) and 170 past the dense reach on the CPU, plus the MTP block's feed
over the prompt on the CPU. The first two prompts after load are slow
(18 s, 9 s for 582 tokens): the resident upload (1.76 GB) and cold pages.
Device memory: 1.76 GB resident weights plus the streamed stacks' buffers;
lowest MemAvailable during the runs 20.0 GB.

Left for phases 2-3:
1. Keep the states and K/V resident on the device between calls instead
   of the per-call upload/read-back; feed the indexer from the device
   (k_proj BF16 on the device) asynchronously.
2. PLE on the device (the BF16 key/value products and the gate/conv;
   ~0.9 s of a 2,048 batch on the CPU), so the residual never comes home.
3. The MTP block's prompt feed and the post-2,051 positions (QSA selection
   on the device), and token generation stay CPU work.
4. Pre-upload the resident weights at load, so the first prompt is not
   the slow one; prefetch the PLE layer's stacks too (3 synchronous copies
   a prompt remain).
