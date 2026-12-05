# Qwen4 on the GPU: measured, not built (2026-12-05)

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

## 4. Decision

Not built. llama.cpp's 2x comes from keeping the activations on the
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
