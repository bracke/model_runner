# Qwen4 on the GPU: measured, then prompts built, then the default (2026-12-05)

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

## 6. Phases 2-3 built: the session kept on the device, PLE, selection and MTP feed there

1. Resident states (`Qwen4_State`'s `Device_` fields). The delta states,
   conv memories, PLE history, every attention layer's K/V, raw indexer
   keys and pooled keys stay in the device's state room and cache between
   calls of a session. Only what the CPU wrote since goes over (its states
   after a CPU-read batch, check round or token; positions it read
   itself, from `Device_Upto` on); nothing comes back after a device
   batch. The host copy is marked behind (`Host_Behind`, `Host_From`;
   `Next_Behind` for the MTP block's cache) and `Device_Home` brings it up
   to date once, before the CPU next reads or writes the session
   (generation, drafting, a CPU-read batch). Ownership: the device's
   `Rooms_Stamp` (writes into the rooms other than a sequence's, plus the
   engine's submission count) noted after the session's own last device
   call; any foreign write or submission in between means the copy is not
   the session's (a full upload follows, or, if the host was behind, the
   call fails). `Clear_Qwen4` (reset) forgets the device copy. The device
   cache is sized to the session's cells (capacity + 1) per attention
   layer, MTP block included.
2. Indexer on the device: k_proj (BF16) as a product of the attention
   layer's sequence, then `Index_Keys` (qwen4.comp mode 4): each
   position's raw key (half where the cache keeps halves) into the state
   room and the pooled key of every pool the batch completes (mean,
   `indexer.k_norm`, rope at the pool's first position from a binary64
   table, half). The CPU's `Index_Keys` and the per-layer mixed-input
   read-back are gone.
3. PLE on the device (layer 1's sequence, five steps): the CPU gathers the
   rows (the hash and the 11 GB table stay there; 7 ms a 2,048 batch warm)
   and puts them in the state room; `Hash_Load`, the key and value
   products (BF16), `Hash_Gate` (per stream: normalized key against the
   normalized residual, signed root through the logistic, gated value
   normalized by `ple_norm_conv` and held to a half, gates to the state
   room), `Hash_Conv` (dilated conv over time with the history, SiLU,
   added to the residual; the history the batch leaves to the other of
   two slots). The residual never comes home between layers.
4. Selection on the device (positions past 2,051): `Index_Queries` (q_proj
   normalized by head, roped), `Index_Scores` (rectified products with
   every visible pooled key, summed over heads and scaled; 64 pools x 4
   positions a workgroup), `Index_Select` (the processor's radix select
   on the scores' bits, a byte at a time, ascending pools, ties at the edge
   to the earlier pool), `Sparse_Attend` (a key head's eight query heads
   of one position over the picked pools' members and its own unfinished
   pool, or every position where it picks nothing, online softmax 64 keys
   a tile). These three are a second pipeline (`qwen4_select`, qwen4.comp
   with `SELECT`) so their shared memory does not hold the other modes to
   fewer workgroups. A layer that selects runs as two submissions (the
   first half carried out), so no sequence passes 40 steps. Batches go to
   the device the whole way (2,048 a call, the last one 64 at least).
5. The MTP block's prompt feed on the device: `Feed_Next` takes 2,048 a
   call; the joining projection (`Dispatch_Batch` over the streams) and
   the block as a Qwen4 attention layer over the cache's MTP slot. It was
   1.4 s of a 2,218-token prompt on the CPU, 0.28 s here.
6. Load: the matrices the layers read but the expert stacks are held on
   the device at load (`Hold_Qwen4` in Prepare; ~1.4 s more load).

Validation (int8 CPU arithmetic as reference):

| check | device prompts | CPU |
|---|---:|---:|
| perplexity 16 x 256 | 9.3780 | 9.3835 |
| perplexity 2 x 2,048 (2,048-position calls) | 6.9913 | 7.0538 |
| perplexity 2 x 4,096, binary32 caches (half the scored positions past the dense reach, selected on the device) | 11.3309 | 11.3696 |

The device's selection reads the same pools as the CPU's but for scores
the two sum in another order. Tiny-fixture test "a tiny qwen4exp past its
dense reach reads two prompts on the device, its states kept there
between them, ..." (Top_K 8: dense reach 11; 64 + 64 positions, both
batches selecting on the device, the second from the states the first
left there; the prediction block fed over the first and a draft after
it on the CPU from its cache brought home; three tokens on the CPU):
every row within 2% of the processor's; it fails (0.09) with the device's
selection switched off.

Speed (release, 8 threads, int8, `tests speed --repeats 1`, 64 tokens
generated with MTP drafting, three alternated rounds, load 2.3-9.5 -- a
build of another session ran through rounds 2 and 3):

| prompt | CPU | device | llama.cpp split, `-ncmoe 6 --no-host 1 -lm mmap` |
|---|---:|---:|---:|
| 582 tokens | 99.1-103.2 | 214.7-236.3 | 183.1-197.6 (pp512) |
| 2,218 tokens | 82.9-93.8 | 259.0-269.2 | 222.0-232.4 (pp2048) |
| 8,269 tokens | 63.8-68.3 | 217.7-234.4 (140.6 once) | 201.0-226.7 (pp8192) |

Generation (tok/s, 64 tokens, MTP drafting) after the prompt: 582 tokens
CPU 14.1-14.3, device 14.0-14.6; 2,218 tokens 12.2-12.4 / 11.5-12.2;
8,269 tokens 12.3-12.8 / 11.1-11.6 (the device runs include the one
read-back of the session, ~0.1 s at 2K; `tests speed` keeps a draft-cost
memo between runs, which turned drafting down in some device runs --
compare with `--no-cache`).

Where a 2,218-token prompt's 8.2 s go (warm): the 2,048 call 6.2 s (state
upload 0.35 s on a fresh session, PLE gather 7 ms), the 170-position call
1.24 s -- nearly all of it the expert stacks streamed (14.6 GB a call
whatever the positions), the MTP feed 0.33 s (it was 1.4 s on the CPU).

First prompt after load (a fresh process, pages warm from a CPU run just
before): the first 2,048-position call takes 23-27 s against 6.1-6.9 s
warm, with or without the matrices held at load -- per layer the time is
in `Prefetch_Stacks` (0.5 s a layer against ~0.02 warm), the copiers
filling fresh mapped buffers for the expert stacks (memmove plus page
faults in the copier threads); from the second call the spare buffers are
reused. The CPU's own first 2,218-token prompt in a process is 25 s, so
at 2K the device's first prompt is level with the CPU's; a shorter one is
slower (below).

Default (step 5): kept opt-in (`--backend device`) -- until section 7,
which found the first prompt's cost elsewhere than here. Warm, the device reads
prompts 2.2-3.5x the CPU and generation after it is unchanged, but the
first prompts of a process pay the fresh-buffer cost above: a one-shot
`run` of the 582-token prompt read it at 33 tok/s on the device against
84 on the CPU (17.6 s against 6.9), and the second prompt of a process is
still slow (582 tokens at 46 tok/s). A one-shot run, the common case,
would get slower; once the first prompt is fixed the switch is one
condition in `Resolved_Backend` (Qwen4 measured, `Runs_Qwen4`, a budget of
8 GB or more -- built and tried, then taken out). Entering the stacks'
pages in the page tables at load (`MADV_POPULATE_READ`) was tried too:
load 30 s longer, the first prompt no faster; taken out.

Greedy text after a device prompt follows the CPU's for a few tokens and
then parts at a near-tie (582 tokens: 4 tokens; 2,218: 8), as phase 1's
did; perplexity says the device reads as well as the CPU.

Left:
1. The first prompts' cost (above): the copiers' fresh buffers. Next to
   try: prefaulted spare buffers for the five stack sizes made at load, or
   the copier writing into buffers allocated once a size.
2. The fixed cost of a call, the expert stacks streamed (~1.2 s, 14.6 GB):
   a batch of 64-150 positions past the first call is about as fast on
   the CPU. Keeping some layers' stacks resident (llama.cpp's
   `-ncmoe 6` holds 13.8 GB) is the lever, against host memory.
3. A CPU fallback of a 2,048-position batch (a device refusal mid-prompt)
   works but reads at ~56 tok/s, below the CPU's own 512-position batches.

## 7. The first prompt after load, found out; the device the default for prompts

The previous round put the slow first calls down to the copiers' fresh
buffers. Timed around the copiers, allocation and each layer, it is not:

1. A fresh buffer costs nothing that matters. Allocating and mapping one
   is 5-6 ms (15 a 2,048 call); a 400 MB `memcpy` into fresh mapped
   device memory runs at 5-6 GB/s, 12-17 into one reused; a fresh
   process reads cached pages of the model through its mapping at
   11 GB/s. Every stack copy of the slow calls ran at 0.16-0.25 GB/s a
   copier, the whole call long, with the drive reading 0.35-0.48 GB/s
   throughout (vmstat): the stacks' pages were not in the host's cache,
   and a mapping read a fault at a time reads 128 KB ahead on this drive
   (`read_ahead_kb` 128, aged QLC flash), 0.3 GB/s. `MADV_POPULATE_READ`
   costing 30 s at load was the same reads.
2. The cache cannot hold them beside the device's memory. The stacks are
   14.6 GB, the file's other matrices 1.8 GB; the device path's own memory
   is ~4.5 GB more than the processor's (1.7 GiB of matrices, the rooms,
   the stack buffers, the result room of a 2,048 batch) and that memory
   is not the cache's to take back. On this machine the cache held 13-15
   GB of the model during the runs; the processor's own working set fits
   it, the device's does not, and every device call read most of the
   stacks from the drive again (14-29 GB a run, against 5-11 for the
   processor).
3. `run` never read on the device. Its session's device rooms were sized
   to the context's capacity, 262,145 cells by default: 7.8 GB of cache
   and indexer keys asked of the device, refused, and the processor read
   every prompt beside the 1.7 GiB of matrices and the 1.8 GiB state room
   the device already held. The "33 tok/s on the device" one-shot figure
   was the processor's, slowed by that memory. Unasked, `run` took the
   device for Qwen4 already (the mixture rule in `Resolved_Backend`), to
   the same refusal.

Fixed:

1. The device's rooms are sized by what the session has reached
   (`Qwen4_State.Device_Cells`): 64 cells and doubling, up to the
   session's. A growth moves every layer's rows, so the host's copy comes
   home first where it is behind (`Device_Home`) and everything goes over
   again with the new layout. A 582-token one-shot run holds 66 MiB of
   context and 87 MiB of states on the device where it asked 7.8 GB.
   The tiny selecting test grows 64 to 128 between its two prompts.
2. A copier reads a stack a run of 8 MB pieces at a time: a run the cache
   holds (80% of its pages or more, `Pages.Held_Percent`) is copied out
   of the mapping as before, one it does not is read from the file past
   the cache (`Pages.Read_Direct`, 8 MB reads): 1.9-2.0 GB/s for the two
   copiers where the mapping gave 0.3-0.5. Four copiers read no more (the
   drive is the bound: 2.1-2.3 GB/s from Python with 2-4 threads).
3. Minimum batch: a call copies all the stacks whatever its length --
   ~1.2 s out of the cache, ~7 s from the drive. Out of the cache that is
   what the processor (~90 tok/s) reads ~110 positions in, ~150 against
   the device's ~300 tok/s; from the drive the processor reads the same
   experts through the mapping's faults and is slower at every length
   (a 2,218-token one-shot prompt: processor 36-45 s, device 17). So a
   trunk batch of 64-159 positions goes to the device only where the cache
   holds less than nine tenths of the stacks (`Short_Batch_There`,
   `mincore` over them, a few ms) or the stacks are under a gigabyte (the
   tiny fixtures); from 160 always; the prediction block's feed (one
   layer's stacks) from 64. Only the cold side of this was measured here
   (the cache never held the stacks in this sitting); 160 is the warm
   figures' break-even, not a measured one.

Measured (release, 8 threads, int8, one model process at a time, load
3-17 from other sessions' builds, MemAvailable ~20 GB at the start --
another process held 5.8 GB of device memory throughout, so the cache
could not hold the stacks in any run; fresh process for every one-shot
figure, alternated):

One-shot `run`, 20 tokens generated (wall includes load and generation;
four rounds, two with `--backend device` and two unasked, which now takes
the device; the "45.9 once" a run whose copies waited on the drive under
another session's build):

| prompt | CPU prompt s | device prompt s | CPU wall s | device wall s | CPU gen tok/s | device gen tok/s |
|---|---:|---:|---:|---:|---:|---:|
| 582 | 11.2-17.5 | 8.2-8.8 | 15.4-23.5 | 17.4-19.4 | 10.2-12.0 | 3.4-5.1 |
| 2,218 | 36.0-78.5 | 16.9-17.6 (45.9 once) | 40.1-85.0 | 25.7-27.7 (62.3 once) | 4.8-11.1 | 3.6-6.6 |

Steady (`tests speed --repeats 3 --no-cache`, 64 generated, median):

| prompt | CPU prompt s (tok/s) | device prompt s (tok/s) | CPU gen tok/s | device gen tok/s |
|---|---:|---:|---:|---:|
| 582 | 6.39-7.16 (81-91) | 6.07-6.35 (92-96) | 12.6-13.3 | 13.7-13.9 |
| 2,218 | 29.0-37.9 (59-77) | 15.9-25.0 (89-140) | 5.4-10.7 | 10.9-11.6 |

The device's steady figures here are the drive's: each call read the
stacks from the file again (55-120 GB a run of four calls against 5-35 for
the processor). Section 6's, with the cache holding the stacks, were
215-236 and 259-269 tok/s; the processor's then 99-103 and 83-94.

Before this round an unasked one-shot `run` of the 582 tokens (head, the
device holding its matrices and the refused rooms' states) read the prompt
in 14.6 s on the processor.

llama.cpp's split (section 6, a quiet machine with the cache holding the
model): pp512 183-198, pp2048 222-232 tok/s; not re-measured -- under
this memory it would stream from the drive as we do.

Validation: int8 perplexity on the device as before to the last digit --
16 x 256 9.3780, 2 x 2,048 6.9913, 2 x 4,096 with binary32 caches 11.3309
(CPU 9.3835, 7.0538, 11.3696); the tiny Qwen4 device tests pass, the
selecting one through a growth of the rooms; Inkling 2 Mini's output
identical (4258225072ef5671); full suite 1,105/1,105.

Default: Qwen4's prompts go to the device unasked
(`CLI.Execute.Support.Resolved_Backend`) where the device runs a Qwen4
layer whole (`Runs_Qwen4`), its budget is 8 GiB or more, and the host has
10.5 GB available when the run starts (the device's ~4.5 GB and the 6 GB
the auto-device policy leaves the host); otherwise the processor, quietly.
Tokens, MTP drafting and the model's weights stay the processor's as
before; `--backend cpu` and `--backend device` choose as they did. With
no usable device (`Device.Open` fails) the run is the processor's as for
every model. The one-shot time to the first token is shorter at both
lengths (the load is ~2 s longer, the matrices put on the device: 582
tokens ~13 s against 15-20, 2,218 ~22 against 38-83), steady prompts are
level or ahead at 582 and ahead at 2,218 even with the
cache unable to hold the stacks, and generation in a steady session is
level; what the device costs is the first generated tokens after a
one-shot prompt read past the cache (left, 1).

Left:
1. Generation right after a device prompt read past the cache starts cold
   (3.4-5.1 tok/s for the first 20 tokens after 582 against the
   processor's 10.2-12.0, whose prompt filled the cache); it warms as it
   goes (steady sessions level).
2. The device's 4.5 GB: the 2,048-position result room and the stack
   buffers are most of what is not matrices; a smaller one leaves the
   cache room to hold the stacks.
3. A 2,218-token prompt is two calls (2,048 + 170), each copying every
   stack: one call of up to 4,096 would copy them once.
