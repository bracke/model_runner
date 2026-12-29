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

## 8. The device's footprint cut; copies through the host's cache; calls of 4,096

Section 7 put the device's trouble down to its ~4.5 GB beside the cache.
Counted (release, 2,218-token one-shot prompt, the engine's counters and
`mem_info_gtt_used`), the device path's peak was 5.7 GB of device memory
over idle, and more of the host's own:

1. 1.78 GB of matrices held at load (`Hold_Qwen4`) -- the same matrices
   the host's cache holds for the processor's tokens, so held twice.
2. 1.66 GB of spare buffers for the stacks' copies: a spare was reused
   only by a stack of its exact size, and the trunk's stacks are 98, 110,
   136 and 144 MB (IQ3_XXS, IQ3_S, IQ4_XS, Q4_K by layer), so fourteen
   were kept where two layers' six are used at a time.
3. The result room: every step's answer of a layer's sequence laid end
   to end (`Plan_Reuse` left a sequence with Qwen4, conv or rule steps
   out), 0.79 MB a position, 1.6 GB at a call of 2,048; the half-precision
   copy and the activation beside it.
4. On the host, the batch rooms (`Fit_Qwen4`) made for every call's
   positions, ~360 KB a position, 0.7 GB at 2,048, of which a device call
   uses four (embedding, streams, prediction block input, hash rows).

Two more things kept the stacks out of the cache, whatever the footprint:

5. The host's reclaim. A device allocation on this machine has kswapd
   give up page cache several times its size (`pgsteal_kswapd` in
   /proc/vmstat): loading with the 1.78 GB of matrices held took 3-9 GB
   of the cache within two seconds while 7-10 GB were free -- most
   likely the driver asking for large contiguous blocks, for which the
   reclaim empties the cache's oldest pages (here, the stacks). Every
   buffer given back and made again pays it again.
6. A piece of a stack 80-99% in the cache was copied out of the mapping
   and its missing pages faulted in at 0.3 GB/s: a 582-token one-shot
   prompt read with 9 of the 14.6 GB cached took 31 s, against 12 s with
   none cached.

Changed:

1. The result room is dealt again within a Qwen4 layer's sequence
   (`Plan_Reuse`): its Qwen4 steps note the steps they name (Other_Step,
   Inject_Step, Extra_Step) and its rule the gate, alpha and beta. 0.30 MB
   a position at 2,225 (723 MB), 0.52 at 256. Exact: int8 perplexity on
   the device to the last digit, and a 2,218-token prompt's first
   token's log-probabilities identical to HEAD's.
2. The device holds no matrix of Qwen4 (`Hold_Qwen4` gone): each layer's
   twenty-odd matrices are streamed as its stacks are
   (`Add_Chained_Product`'s Streamed), fetched a layer ahead with them
   (`Prefetch_Stacks`'s Also, exactly the ones the sequence names;
   `Prefetch_Slots` 8 to 64). A call copies 16.4 GB where it copied 14.6,
   inside the layer before's run; load is 0.6 s shorter.
3. A stack's copy goes into a buffer of the largest stack's size
   (`Prefetch`'s Class, 144 MB), so any stack takes any other's buffer;
   the other matrices take a spare of their size to a quarter more
   (`Take_Spare_Fitting`); a fitted buffer is kept back while fewer than
   128 are (`Max_Spare`; any other 64, as before). Nothing is given back
   between prompts: tried (the rooms and spares given back once the
   processor takes over, `Device_Home`), each next prompt's allocations
   had the reclaim take 1-3 GB of cache more, and steady prompts read
   190-254 tok/s against 235-271 kept.
4. The host's batch rooms: a device call makes room for its positions in
   the four it uses (`Fit_Qwen4`'s Device_Only); the processor's read of
   a batch (a refusal) makes the rest first.
5. A copier copies a piece of a fitted copy out of the mapping only
   where the cache holds every page of it; else, where the host has room
   for every stack and 4 GiB beside (`Device_Layers.Cache_Stacks`), it
   reads it through the cache (`Pages.Read_Cached`, buffered `pread`
   with sequential advice; eight copiers for a matrix not wholly held,
   two for one held), so the stacks stay for the tokens and the next
   prompt; past it (`Read_Direct`) otherwise.
6. A call takes up to 4,096 positions (`Qwen4_Device_Most`, and the
   model's batch limit with it): a 2,218-token prompt is one call, not
   2,048 + 177, an 8,269-token prompt three, not five.

Device memory over idle (`mem_info_gtt_used`, peak of a one-shot run):

| prompt | before | now |
|---|---:|---:|
| 582 | 4.28 GB | 1.53 GB |
| 2,218 | 5.69 GB | 2.49 GB |
| 8,269 | 6.77 GB | 4.38 GB (calls of 4,096) |

and the host's own batch rooms 0.5 GB less at a call of 2,048. The
target of section 7 (well under 1.5 GB more than the processor's) is met
at 582 and not past it: what is left is two layers' copy buffers (~1.0
GB), the result room (0.3 MB a position) and the half-precision copy and
activation of a call, and the session's cache. With 25 GB available, as
in this sitting, the cache now keeps every stack and the other matrices
through a run (15.4-15.8 GB of the first file held after every device
run, as after the processor's), where before a device run left 8.6-10.6.

Measured (release, 8 threads, int8 caches f16, MTP drafting; one model
process at a time; MemAvailable 24-26 GB at the start, nothing else on
the device; load 3.7-11 is this run's own threads and another session's
editor; HEAD is de79b412).

One-shot `run`, 64 tokens generated, a fresh process each, alternated,
two rounds: cold is the model's pages dropped first (`posix_fadvise
DONTNEED`), warm is the page cache the run before left. Time to the
first token (with load), the prompt's own time, the first 20 tokens'
rate after it and all 64's, wall:

| prompt, cache | backend | first token s | prompt s | first 20 tok/s | 64 tok/s | wall s |
|---|---|---:|---:|---:|---:|---:|
| 582 cold | HEAD device | 14.0-15.9 | 8.6-8.8 | 3.3-4.1 | 4.9-5.3 | 28.7-30.8 |
| 582 cold | device | 12.1 (28.8) | 9.8 (21.2) | 11.6-12.1 | 12.3-13.2 | 18.6 (34.8) |
| 582 cold | CPU | 21.1-23.0 | 19.3-20.9 | 8.7-12.2 | 9.2-12.2 | 28.7-30.9 |
| 582 warm | HEAD device | 12.0-12.2 | 8.7-8.8 | 8.1-9.9 | 9.1-9.8 | 20.5 |
| 582 warm | device | 5.0-5.3 | 3.0-3.2 | 13.5-14.0 | 12.5-14.4 | 10.3-12.4 |
| 582 warm | CPU | 7.9-10.2 | 6.5-8.3 | 10.8-15.3 | 10.7-14.4 | 14.4-18.6 |
| 2,218 cold | HEAD device | 23.2-24.9 | 17.1-18.0 | 3.4-3.7 | 4.1-4.5 | 39.0-43.2 |
| 2,218 cold | device | 14.9-15.1 | 12.4-12.6 | 10.7-11.8 | 11.2-11.9 | 22.7-22.8 |
| 2,218 cold | CPU | 42.8-50.7 | 41.1-48.3 | 10.2-11.7 | 9.9-12.4 | 49.2-57.7 |
| 2,218 warm | HEAD device | 21.9-22.7 | 18.3-18.4 | 4.1-8.8 | 5.8-9.3 | 30.8-35.1 |
| 2,218 warm | device | 11.6-13.0 | 9.4-10.4 | 10.8-12.9 | 10.4-13.0 | 18.6-20.8 |
| 2,218 warm | CPU | 27.8-29.0 | 26.3-27.2 | 11.7-13.2 | 12.0-13.2 | 35.0 |
| 8,269 cold | HEAD device | 59.1 | 53.0 | 3.6 | 4.3 | 76.3 |
| 8,269 cold | device | 42.9 | 40.6 | 12.1 | 12.0 | 50.0 |
| 8,269 cold | CPU | 141.4 | 139.6 | 12.3 | 11.4 | 148.3 |

HEAD's "warm" is not warm: its load evicted the stacks again (it read
16-32 GB from the drive a warm run, 24-81 GB cold); a device run now
reads 0.9-2.1 GB warm and the 16.4 GB of the matrices once cold. The
cold device rows are eight copiers through the cache, alternated with
four (582: 11.9-12.9 s prompt, first token 14.7-15.3; 2,218: 14.3-15.2
and 17.0-17.8); the warm ones four (a matrix the cache holds whole is
copied by two either way). The figures in brackets are the first pair
after a build, both copier counts reading the drive at ~0.3 GB/s
throughout (four copiers: 59.5 s). Reading through the cache costs the
cold prompt at 582 (9.8 s against HEAD's 8.6-8.8 past it) and buys
every token after it and the next prompt.

Steady (`tests speed --repeats 3 --no-cache`, 64 generated, median;
two alternated rounds at 582 and 2,218, one at the others; the cache
holding the model):

| prompt | CPU prompt s (tok/s) | device prompt s (tok/s) | HEAD device s (tok/s) | CPU gen tok/s | device gen tok/s |
|---|---:|---:|---:|---:|---:|
| 128 | 1.39 (92.2) | 1.48 (86.3) | | 14.7 | 13.8 |
| 208 | 2.25 (92.6) | 1.41 (148.0) | | 14.2 | 13.3 |
| 265 | 2.79 (94.8) | 1.67 (158.3) | | 13.8 | 13.8 |
| 582 | 6.38-6.50 (89.5-91.3) | 2.51 (231.5) | 4.98 (116.8) | 13.3-13.5 | 14.0 |
| 2,218 | 23.9-26.8 (82.8-92.7) | 8.85-8.94 (248-251) | 13.33 (166.4) | 11.7-12.3 | 11.9-12.2 |
| 8,269 | 118.7 (69.7) | 36.5 (226.7) | 36.9 (223.9) | 12.8 | 11.5 |

HEAD's steady figures are what its own runs leave the cache: each of
its processes' load and copies took the stacks out of it again (15.8 GB
held before its 582 run, 11.7 after, 9.5 after its 2,218 run; 8.9 GB
read from the drive at 8,269), so its calls read part of every prompt's
stacks from the drive. Warm, the copies hide under the layers' work:
in an A/B of the same tree with the matrices held, streaming them cost
nothing measurable (582: 221-231 tok/s against 232-235 held; 2,218:
259-264 against 256-265), and a call of 4,096 gains nothing warm either
(8,269 tokens in 36.5 s against HEAD's 36.9 with five calls, its cache
full from the runs before); it gains where the copies come from the
drive (one-shot above, 40.6 s against 53.0). What the device path read
from the drive in these steady runs: 0.3-1.8 GB a run of three; device
memory over idle 1.3-1.5 GB at 582, 2.5 at 2,218, 3.9 at 8,269 (HEAD
6.6).

The warm break-even with the processor, re-measured (one round): a
call out of the cache takes 1.4-1.5 s up to ~200 positions (128: 1.48 s,
208: 1.41, 265: 1.67, 582: 2.51), the processor n / 92 (1.39, 2.25,
2.79, 6.4): even at ~135 positions, where section 7 put it at 150 from
14.6 GB at 1.2 s. `Device_Held_Least` 160 to 144: a batch of 144 or more
goes to the device whatever the cache holds, one of 64-143 where the
cache holds less than nine tenths of the stacks.

Validation: int8 perplexity on the device to the last digit as before
(16 x 256 9.3780, 2 x 2,048 6.9913; the perplexity tool's calls are 512
positions, so these check the reuse, the streaming and the copiers, not
the call of 4,096); over two 4,096-token chunks of the perplexity corpus
with binary32 caches 8.6433 here and with HEAD's tests binary (section
6's 11.3309 was another text, not at hand). A 2,218-token prompt's first
token log-probabilities identical to HEAD's at 2,048-position calls; as
one call of 2,225 they move as far from HEAD's as HEAD's from the
processor's (1.27 and 1.08 at most over the first twelve tokens' top
entries above -8), the near ties after differing. The tiny Qwen4 tests
pass (5 of 5); Inkling 2 Mini's output identical (4258225072ef5671); the
full suite passes (1,105 of 1,105); dev and release builds warning-free.

Default: unchanged in its terms -- the device takes Qwen4's prompts
unasked where it runs a layer whole, its budget is 8 GiB or more and the
host has 10.5 GB available. Re-checked against the new footprint: the
device's peak is 1.5-2.5 GB at the common lengths but 4.4 GB at a call of
4,096 positions 8,269 deep, which with the 6 GB the auto-device policy
leaves the host is the same 10.5 GB. Where the host has room for every
stack and 4 GiB beside (~19 GB available), the copies go through the
cache and everything above holds; between 10.5 and that, they go past it
as in section 7 (prompts still well ahead of the processor's, the first
tokens after one slower).

Left:

1. The host's reclaim on the device's allocations (finding 5): a fresh
   process still makes 2-3 GB of buffers and its load and first prompt
   give up 1.5-3 GB of the cache for them. Buffers made from the host's
   own memory (`VK_EXT_external_memory_host`, as `Take_Host_Memory`
   imports the mapping) would not go through the driver's pool: tried in
   section 9, a loss.
2. A call of 4,096 at depth peaks at 4.4 GB of device memory; a call
   sized to the host's room (2,048 where it is short) would let the rule
   ask less.
3. The first prompt from a cold cache at 582 tokens reads through the
   cache in 9.8 s against 8.6-8.8 past it (the drive answers reads
   through the cache in 128-256 KB requests); for a short prompt with
   generation after it the cached read wins overall (wall 18.6 against
   28.7-30.8), for a prompt alone it does not.

## 9. The copy buffers from the host's own memory: tried, a loss

Section 8's first open item: make the device's buffers out of memory the
process maps itself (anonymous, 2 MiB aligned) and imports
(`VK_EXT_external_memory_host`), so that no allocation goes through the
driver's pool and its high-order pages. Tried twice, and the code left
as it was.

A standalone Vulkan program first (RADV 780M; a fresh process each; the
first shard's 17.2 GB in the page cache; N buffers of 144 MB written by
the processor, as the copiers write them; `pgsteal_kswapd` 3 s after;
the device's read rate a plain sum over every buffer, best of three;
"submit" a submission of one tiny dispatch):

| buffers | steal (kswapd + direct) | make + fill | device reads | a submission |
|---|---:|---:|---:|---:|
| driver, kind 3, 8 x 144 MB | 2.25 GB the first run, 0.09 the next | 0.24 s | 68.3-68.6 GB/s | 47-50 us |
| driver, kind 3, 16 x 144 MB | 0.84, 0.11 | 0.54-0.64 s | 68.5-69.1 GB/s | 43-51 us |
| imported, 4 KB pages, 8 | 0.01 | 0.47 s | 44.8 GB/s | 9.0 ms |
| imported, 4 KB pages, 16 | 0.02 | 1.01 s | 45.1 GB/s | 19.1 ms |
| imported, MADV_HUGEPAGE, 8 / 16 | 0.07-0.08 / 0.19-0.83 | 0.76-2.15 s | 44.9-45.1 GB/s | 8.6-18.2 ms |

1. Imported memory is not reclaimed for: the hypothesis holds, the
   steal is the driver's (and it varies: the first run after the cache
   filled took 2.25 GB for 1.2 GB of buffers, the next 0.09 -- the
   driver's pool keeps the last process's pages until a shrinker takes
   them).
2. But the device reads it 35% slower: it is mapped a 4 KB page at a
   time where the driver's own memory is mapped in large fragments. Not
   the snooping: the driver's cached kind (5, the one a host pointer is
   offered as) reads at 67.7 GB/s.
3. And every submission pays for it: the kernel checks every page of
   every imported buffer at each submission, and RADV lists every
   imported buffer in each, whether its commands name it or not (9.5 ms
   with eight imported and one named) -- about 8 ms a GB imported, a
   submission.
4. Large pages would cure both (two buffers with the memory free: 63.9
   GB/s, 0.2 ms a submission), but with the cache full the kernel cannot
   make them: 1,722-3,444 compaction stalls, direct reclaim 0.05-0.51 GB,
   no large page got, and the same 45 GB/s and 9-18 ms.
5. Limits: the alignment asked is 4 KB; a host pointer is offered as kind
   5 only (heap 0, host-visible, coherent, cached); one import of 1,152 MB
   and 50 of 144 MB in a process were taken. `mlock` changes nothing.

Then in the engine (an experiment build: a fitted prefetch's buffer, the
streamed stacks and matrices, from an anonymous mapping imported with
`Take_Host_Memory`, 49-50 a run; a second variant every buffer of 8 MB
or more, the rooms too). One-shot `run`, section 8's harness, 64 tokens,
release, alternated; cold is the model's pages dropped first, warm the
cache the run before left (here: after a cold run, the case where the
pool is empty); the prompt's own time, the reclaim's steal, what the warm
run read from the drive:

| prompt, cache | driver (HEAD) | copy buffers imported | everything imported |
|---|---|---|---|
| 582 warm after warm | 3.19, 3.19 s; steal 0.14 | 3.83, 3.83 s; 0.18-0.33 | |
| 582 cold | 9.7-9.9 s (16.0, 29.3 under load) | 10.3-10.4 (22.0) | 10.5 |
| 582 warm after cold | 3.5-4.0 s, read 1.2-2.7 GB, steal 1.3-2.2 (*) | 3.46-3.72, 0.2-0.6, 0.4-0.8 | 4.77, 0.04, 0 |
| 2,218 cold | 12.2-12.4 s | 13.8-14.7 | 14.9 |
| 2,218 warm after cold | 9.7-10.6 s, read 1.3-2.4 GB, steal 1.5-2.5 | 11.0-11.4, 2.1 GB, 1.2-1.9 | 14.8, 1.8 GB, 1.5 |
| 8,269 cold | 45.0 s | 56.1 | |
| 8,269 warm | 44.6 s, read 3.6 GB, steal 3.7 | 45.6, 2.6 GB, 2.9 | |

(*) and in two more pairs 9.1 and 11.9 s, 1.5 and 2.1 GB read from the
drive.

At 582 the imported buffers keep the stacks in the cache where the
driver's lose 1-2 GB of them (the worst pairs 9-12 s against 3.5-3.7),
but where nothing is lost they cost 0.6 s a call (3.83 against 3.19),
and with the rooms imported too 1.3 s (4.77). At 2,218 and 8,269 they
cost 1-11 s and do not stop the reclaim: a call's rooms and the host's
own batch rooms are 2-4 GB more of the host's memory whoever maps it,
and with 4 GB free beside a full cache that is taken from the cache
anyway. Token generation (the processor's) unchanged either way.

Decision: not built. The cost (8 ms a GB imported for every submission,
a third less read rate) is paid on every call; the gain only on a run
after the driver's pool was emptied, and at the common lengths not even
then. What would help instead is fewer fresh driver allocations a
process (a call sized to the host's room, section 8's item 2), not where
they come from.


## 10. Calls sized to the host's memory; the default from 8.5 GiB

Section 8's second open item: size each device call, and what it makes,
to what the host has available, so that a process makes its rooms once
and the default rule can ask for less than 10.5 GB.

Changed:

1. A plan at the start of each `Evaluate_Batch` that goes to the device
   (`Llama.Plan_Qwen4_Device`, from MemAvailable): the prompt's rest
   (`Llama.Expect_Prompt`, which `Generation` now calls before the
   prefill, or the batch's own length) in as few calls as leave the host
   6 GiB, each as long as the others and a multiple of 64 positions,
   between 512 and 4,096; a rest past 4,096 in calls that divide the
   4,096-position batches `Batch_Limit` cuts. What a call would make is
   counted from the model: seven of the largest stack's size for the two
   layers' copy buffers (1.0 GB), ~0.6 MB a position for the rooms that
   grow with a call (device and host), ~43 KB a cell of the session's
   cache, the state room, and 1 GiB for what the run takes once the
   prompt is read (below); what the device and the host already hold for
   it counts as made, and the allowance only while the device holds
   none of it yet. With no room even for 512 positions, where the call
   would make anything, the processor reads the prompt, as where the
   device refuses a call; where the device holds all a call needs it
   goes on there (an intermediate build handed an 8,269-token prompt's
   second batch to the processor at 5.8 GiB available, its own rooms on
   top, and was ended by the watchdog at once).
2. The rooms that grow with a call -- the activation, the angles, the
   half-precision copy, the results (`Products.Run`) -- are made at the
   plan's length when a call has to grow them (`Set_Room_Floor`), not at
   each longer call and each larger layer sequence in turn; the host's
   batch rooms the device path uses likewise (`Fit_Qwen4`). Kept between
   prompts as before: a steady session's second and third prompts made
   nothing on the device (the plan counting 2.4 GB held, nothing to come
   but the after-prompt allowance).
3. The session's cache cells there are made for the whole prompt at its
   first call (`Device_Layers`, from `Expect_Prompt`): a prompt of 8,269
   makes 16,384 cells once where it grew 4,096, 8,192, 16,384, moving
   every layer's rows at each growth.
4. Whether the copies read through the host's cache is decided with the
   call's rooms counted (`Device_Cache`): room for every stack and 3 GiB
   beside after what the call makes, where `Cache_Stacks` counted none
   of it and 4 GiB.

Classes were tried first (rooms at the prompt rounded up to 512, 1,024,
2,048, 4,096): at 582 tokens they made rooms for 1,024, 0.2 GB more of
the device, and a one-shot prompt read 0.1-0.3 s slower; the prompt's
own length rounded to 64 is used, rooms only growing.

Measured (release, 8 threads, int8, f16 cache, MTP; one model process at
a time; load 2-9, other sessions' builds; HEAD c7fa9cfc). With the host
roomy (MemAvailable 24-26 GiB), one-shot `run`, 64 tokens; prompt s,
peak device memory (`mem_info_gtt_used`, idle 0.5 GiB):

| prompt, cache | HEAD prompt s | now prompt s | HEAD peak GiB | now peak GiB |
|---|---:|---:|---:|---:|
| 582 warm | 3.32-3.59 | 3.38-3.57 | 2.00-2.01 | 2.03 |
| 582 cold | 9.97 | 10.22 | 2.00 | 2.03 |
| 2,218 warm | 9.77-10.15 (19.95 once) | 9.49-10.05 (12.4 under load 6) | 2.93 | 2.94 |
| 2,218 cold | 56.9 (the drive shared) | 12.41 | 2.93 | 2.94 |
| 8,269 warm | 39.4-40.1 | 38.6-39.1 | 4.76-4.97 | 4.51 |
| 8,269 cold | 41.5 | 40.3 | 4.76 | 4.51 |

Steady (`tests speed --repeats 3 --no-cache`, median; outputs identical
to HEAD's): 582 231.4 tok/s (HEAD 228.7), 2,218 255.7 (256.9), 8,269
224.1 (221.8); generation 13.95/12.00/11.70 against 13.81/12.17/11.43.
With the host roomy nothing moves but at 8,269 (0.25-0.45 GiB less of
the device, one cache growth where three); the plan is for the host
short of memory.

With the host short of it (a memory hog started and stopped by the
harness, MemAvailable at the plan as given; warm is whatever the run
before left, here 3-9 GB of the model; a watchdog killing the run below
6 GiB available):

| available | prompt | backend | prompt s | first token s | first 20 tok/s | least available GiB |
|---|---|---|---:|---:|---:|---:|
| ~16 GiB | 2,218 | HEAD device | 10.9 (26.4 once) | 13.5 (33.6) | 9.6 (2.2) | 13.6-13.8 |
| ~16 GiB | 2,218 | now device | 10.9-11.5 | 13.9-15.0 | 5.5-5.9 | 12.7-13.8 |
| 8.4-9.2 GiB | 582 | HEAD device | 7.8 | 10.7 | 4.7 | 7.2 |
| 8.4-9.5 GiB | 582 | now device | 9.0-9.8 | 12.8-13.9 | 2.4-4.2 | 6.2-6.9 |
| ~9 GiB | 582 | processor | 23.3 | 25.9 | 5.1 | 8.9 |
| ~7.3 GiB | 582 | processor | 45.5 | 52.0 | 3.2 | 6.6 |
| ~9.5 GiB | 2,218 | HEAD device | 11.9 | 15.1 | 3.9 | 6.05 |
| 8.5-9.5 GiB | 2,218 | now device, one call of 2,240 | 13.1-13.3 | 16.7-18.1 | 3.5-3.9 | 5.9-6.2 |
| 8.6-9.2 GiB | 2,218 | now device, cut to 1,152 or 768 | 16.2 | 19.1 | 4.0 | 5.7-6.1 |
| ~9.7 GiB | 2,218 | processor | 78.4 | 82.2 | 3.9 | 8.7 |

1. Below ~19 GiB the cache holds neither path's matrices; the device's
   prompts read the stacks past it (2 GB/s), the processor's fault them
   in through its mapping (0.3 GB/s): at 8-10 GiB the device reads 582
   tokens 2.5-5x and 2,218 tokens 5-6x faster than the processor, and
   the tokens after are as slow on both (3-6 tok/s, the processor's,
   reading the same evicted experts).
2. Sized to the room, a 2,218-token prompt at 8.6-9.2 GiB is read in two
   calls of 1,152 or three of 768, each copying all 16.4 GB of matrices
   from the drive: 16.2 s in two calls against one call's 13.1-13.3.
3. And the cut did not keep the host's 6 GiB through the run: the least
   available fell below 6 GiB in five of six runs at 2,218 with the call
   cut (the watchdog ending them in the tokens after the prompt), and to
   5.9-6.2 GiB in the three with one call of 2,240 started at 8.7-9.7
   GiB. Under this pressure MemAvailable moves by a gigabyte with the
   processor's own reading during the tokens and with other processes;
   the 0.4-0.7 GB a cut saves at 2,218 is inside that. What the plan
   counts beside the call (the copy buffers, the cache, the allowance) is
   most of what the device path holds at these lengths. Without the
   reserve and allowance counted (an intermediate build, 7.3-8.6 GiB
   available) two runs fell below 6 GiB within six seconds of starting.

An 8,269-token prompt at 10.6-10.9 GiB available: HEAD's calls of 4,096
(cells grown 4,096, 8,192, 16,384) and the plan's of 2,048 (cells made
at 16,384 at once) peak at 3.7 and 4.0 GiB of the device and both end
under 6 GiB available at the prompt's end (5.8-5.9, the watchdog),
HEAD after 61 s, the plan's after 27 s with its first two calls read;
at 4,096 a call the plan's estimate came out 0.7-0.8 GiB short of what
the host gave up by the prompt's end. A 2,218-token prompt at the same
level: 13.0 s, least available 7.5 GiB.

Default: lowered from 10.5 GB to 8.5 GiB (9.1 GB) available as the run
starts (`Resolved_Backend`'s Qwen4_Host_Room): the 6 GiB the auto-device
policy leaves the host and the plan's smallest call, 2.4 GiB with the
after-prompt gigabyte, and the 0.2 GiB the load takes before the first
plan. Between 8.5 GiB and what a longer prompt needs, the plan cuts the
calls or hands the prompt to the processor. The device's prompts win
there by 2.5-6x (above); the tokens after are the processor's either
way.

Validation: int8 perplexity on the device to the last digit (16 x 256
9.3780, 2 x 2,048 6.9913, 2 x 4,096 with binary32 caches 8.6433); the
steady runs' outputs identical to HEAD's at 582, 2,218 and 8,269; the
tiny Qwen4 tests pass (5 of 5); Inkling 2 Mini's output identical
(4258225072ef5671); the full suite passes (1,105 of 1,105); dev and
release builds warning-free.

Left:

1. MemAvailable under pressure moves by a gigabyte with what other
   processes and the processor's own tokens do; the plan's 6 GiB holds
   at the prompt's start, and long prompts (2,218 at 9 GiB, 8,269 at
   10.9) ended 0.1-0.4 GiB under it. An allowance of ~1.8 GiB would hold
   it, at the price of the processor reading those prompts 5-6x slower.
2. The copy buffers (two layers' stacks, 1.0 GB) are what the prefetch
   a layer ahead needs; a smaller depth would let the copies stall the
   layers. Not changed.

## 11. Generation split: the trunk's back on the device, a ring of states

Section 10 left the tokens on the processor: 16.4-17.2 tok/s with MTP
(about 12.6 undrafted) on a 626-token code prompt, against llama.cpp's
split (`-ngl 99 -ncmoe 6 --no-host`) at 20.9-21.9 with MTP, 14.8-15.6
without.

What a token's layer cost on the device, measured first with the
experts held there: the prompt's layer sequence at one position, 1.45
ms a layer (34 layers 41 ms a token), against ~1.74 on the processor.
Two things came out of that measurement:

1. A token's mixture went through the batch's listed products and the
   routing's inversion (60 us a layer). A one-position call now gathers
   its experts straight from the routing (`Add_Gathered_Product`, as
   every other mixture's token does): 1,584 -> 1,535 us a layer.
2. `Short_Batch_There` (a residency walk over every expert stack, 13 GB
   of pages) cost ~90 ms whenever it was evaluated; only a short batch
   that is not a prompt's first reaches it, which a split never does.

The split (`Qwen4_State.Split_From`, Device_Layers' `Plan_Split`):

- Decided at a session's first trunk call, once an engine: layers are
  held on the device from the last back -- each layer's experts and
  other matrices (`Hold_Pair`, `Hold`) -- while the host keeps 7 GiB
  available and the device's budget enough for the full session beside them;
  the hash embedding's layer and those before it stay the processor's.
  `Qwen4_Split_Reserve` counts the complete five-slot state layout, every
  attention layer's cache including prediction, and both binary32 and binary16
  cache buffers with the allocator's capped quarter padding. The existing
  2 GiB working allowance remains a floor; larger streamed stack classes add
  their two sets of copy buffers and bounded prompt working estimate.
  Companion matrices count with each pinned layer. A later session gives
  layers back when its larger reserve needs the room. Fewer than eight
  layers held, no split.

  A split allocates its full device cache extent, including the prediction
  cell, on first use. Later prompt growth cannot require old and new copies
  of that cache at the same time. Other device paths retain their existing
  incremental growth. The former fixed 2 GiB allowance covered all buffers
  together; the measured 35B session retained 2,671,360,768 bytes besides
  weights after prompt growth and prediction feed. That exceeded the old
  allowance. A conservative reported-budget diagnostic at 15.8 GB reproduced
  admission beyond that guideline; the same bounded input stays within it
  after this repair. This establishes allocator accounting, without proving
  that it alone caused the earlier real-task timeout.

  Historical measurements with the old fixed allowance held layers 6-39 on
  Qwen4-35B-A3B, llama.cpp's `-ncmoe 6`: a 3 GiB margin held 31 layers
  (MTP 19.12 tok/s), 2 GiB held 34 (20.35), and 1.5 GiB held 36 (19.85).
  These are historical speed results, not measurements of the revised planner.
- Every trunk call reads the front on the processor, its states and
  caches the host's alone, and hands the streams to the device, which
  reads its layers in one go and hands them back for the head.
- The device's linear states are a ring of five slots
  (`Qwen4_Split_Ring`): each position's states go to the slot the
  position after it reads, so a check round of up to four positions
  leaves every state a rewind into it can want. `Qwen4_Rewind` carries
  the front's states from its records as before and moves the device's
  by position alone. A longer round goes to the processor, the
  device's states brought home first.
- The session's device states stay there between calls, so a session
  that has left the host behind is the rooms' holder
  (`Qwen4_Take_Device`): another session that runs there brings the
  holder's states home first. Checkpoints and snapshots bring the
  device's layers home (`Qwen4_Home`, which reads only them in a
  split).
- The device's clock is held through each split call (`Hold_Clock`):
  idle while the processor reads the front and the head, it sat at its
  lowest and the device's part of a round took 61 ms against 53 held
  (MTP 18.2 -> 19.0 tok/s).

A whole-trunk call for long batches in a split (the front's states sent
up, its experts streamed, the front brought home after) was built and
measured: 135-148 tok/s against the processor's front at 194. The
device reads a 512-position layer in 37-42 ms, so even the held layers
alone read ~400 tok/s, and the copies and the front brought home cost
more than the processor's six layers. Removed.

Two things a /work prompt found that the speed runs did not:

1. The prediction block's feed over a prompt still went to the device in
   calls of up to 4,096 positions; their rooms beside the held layers were
   more than the device had ("radv/amdgpu: Not enough memory for command
   submission", a 6,650-token /work prompt and an 8,650-token speed
   prompt). In a split the feed goes in the processor's batches (512), as
   the trunk does.
2. Past the dense reach a token's attention picks its pools, and the
   device's sparse attention (`qwen4.comp` mode 8) was a workgroup a key
   head of a position: four for a round of two, each walking the ~2,100
   keys of its picks, 2.24 ms of a 3.17 ms attention layer at 8,650
   positions. A call of up to four positions now splits the keys into
   chunks of 256 or more (at most 16), each workgroup leaving its running
   most, sum and sums of values in the state room and the last to finish
   -- an atomic counter a key head of a position -- joining them: 0.68
   ms. Greedy text with and without the chunks agrees for ~30 tokens and
   then parts at a near-tie, both coherent. At 8,650 positions, MTP:
   8.9-11.2 -> 15.7 tok/s, against the processor's 14.9; prompt 156
   against 79.

3. A split was decided only at a session's first call with nothing
   committed, and /work's sessions mostly begin by adopting a kept
   prompt: they never split, and read their prompts down the whole-device
   path beside the held layers. It is decided wherever the host holds all
   of the session (fresh or adopted) now.

The holding is the split's one cost a run pays once: ~13 GB at the first
trunk call of a process. The cache held 1.9 of the files' 28.7 GB, and
the device's 13 GB of memory is the host's, so the held layers are read
from the drive: through the mapping's faults (Qwen4 keeps its file pages,
`Keep_File_Pages`) 13.8 s; past the cache in large reads, their pages
given back, 8.3 s (33 layers, 1.5 GB/s; the drive reads 2.0 GB/s in one
stream, 3.0 in four).

Session switches (`Qwen4_Take_Device`) were measured on a delegate trial
before anything was built for them: two takes, the holder's states home
in under a millisecond, 18 sends of states in all 0.2 s. Not worth rooms
a session.

agent-trial with Qwen4 (edit, find, delegate, one each): all PASSED, the
first run's edit failing on the feed's rooms before item 1 above; after
items 1-3, edit 373 s (replies 4,500 tokens at 17.0 tok/s), find 160 s,
delegate 199 s.

Measured, three alternated pairs, 626-token code prompt, 128 tokens:

| | processor | split |
|---|---:|---:|
| generation, MTP | 16.38 / 16.77 / 17.21 | 20.40 / 20.48 / 20.45 |
| prompt | 105.2 / 107.4 / 109.8 | 194.4 / 187.0 / 193.1 |

An MTP round: the front (six layers, two positions) ~18 ms, the
device's part ~55 ms, the head, the draft and sampling ~25 ms.

Validation: perplexity 16 x 256 9.3736 against the processor's 9.3759
(95 s against 288), 2 x 2,048 7.0073 against 6.9735 (86 s against
255); undrafted output identical to the processor's (5be45deb5ba0d22a);
the tiny-fixture test "a generation split reads tokens, rounds, another
session and a checkpoint as the processor does" (a split of two layers,
two pools picked: a prompt, tokens, a round of three with two kept, a
second session between, a checkpoint gone back to, the attention in
three chunks (`Set_Sparse_Chunks`); within 2% of the processor at every
step, and a join halved on purpose fails it at 4.5%).

Two proposals a round from the block, measured on the split (the
device's round of three positions costing it ~1.35x one): unfloored,
+4-6% on a short prompt and -7% on the 8,650-token document (its second
proposal kept 16% of the time); adapting, -6% there; two only above a
draft floor of 0.9, +7/+10/+3% in one sitting and -0.6/+4/-4% in the
next (three alternated pairs each, code / prose / document). Not a
default: one a round stays. The floor itself was ignored for sampled
drafts; it now reads the proposal's probability in the distribution it
was drawn from (`Generation.Request.Draft_Floor`).

The round's tail on the processor, measured (626-token code prompt,
MTP): the trunk 81 ms of a ~102 ms round, the head over the round's two
positions 11.1 ms (one batched pass of the 417 MB Q6_K head, 38 GB/s),
and the prediction block twice -- the draft (~1 ms and its 65,536-row
head) and the feed of the kept tokens, 5-20 ms. The feed went the
processor's way through `Device_Home`, and in a split the host is always
behind the device's layers: every round brought their states home
(~55 MB) and the attention cache since the last time. It brings home
the block's own cache alone now (`Qwen4_Home`'s Trunk False), ~1 ms.
Three alternated pairs: code 18.64 -> 19.65 tok/s (+5.4%), the 8,650-
token document 12.8/14.3 -> 14.8/15.6 (+9-16%; a third old run at 6.5
was disturbed). Text unchanged: drafted and undrafted, device and
processor all write the same 128 tokens.

The round's device part, per 2-position linear layer (~2.0 ms, the
device's clock 1.2-1.35 GHz of 2.7): the experts' inversion and three
listed products ~600 us (~33 GB/s, the IQ3 decoding arithmetic-bound at
that clock), the large Q6_K/Q8_0 products ~50 GB/s, the hyper-
connections' 8192x256 products ~25 GB/s, ~15 small steps ~150 us. The
clock was the lever before the kernels: the processor's pool workers
waited active through the whole evaluation (Expect_Work), the device's
~55 ms included, beside a device that shares the processor's power.
Through the device's part of a split call the pool's expectation is
set aside now (`Pause_Expecting`), its idle workers parked. Three
alternated pairs: code 19.31 -> 19.89 tok/s (+3.0%, every pair ahead),
processor time 68 -> 44 s, the device's mean clock 1,346 -> 1,526 MHz;
the 8,650-token document 14.79 -> 15.03 (+1.6%).

The few-vector Q8_0 walk (`row_product_wave_low.comp`, VEC) gave each
quarter of a workgroup a group of 256 columns; a row of fewer than four
left the other quarters idle -- the hyper-connections' 8192x256 products,
two a layer, ran at a quarter of the lanes. Each quarter takes a row of
its own there now (a gated pair's arms too, so pair and parts sum
alike): 88.8 -> 73.8 us a product at two positions, ~1 ms a round, not
resolved end to end by four alternated pairs (20.16 against 20.09);
output identical. Still ~30 GB/s: the rest is the per-workgroup
activation loads and reductions, not the lanes.

The head on the device. Undrafted the split now reads as llama.cpp's
(ours 14.7 tok/s at 626 positions; its 14.8-15.6 this morning, its load
lost the device in the evening): the layers' kernels are not what
trails its MTP. llama.cpp keeps the output head on the device too; ours
read it on the processor, 11 ms a round. In a split the head goes to
the device now (held beside the layers by Plan_Split; the session's
stamp noted after it, the processor's product where the device refuses
it): three alternated pairs, code 20.25 -> 20.67 tok/s, the 8,650-token
document 14.86 -> 15.4 (a 7.6 in the second pair did not recur in four
more, 14.6-15.4). Text: the device's head rounds otherwise than the
processor's, so near-ties part where they did with the processor.

What limits the split is the host's memory, not the device's budget.
The device's held layers are pinned host memory, and the processor's
front reads its own layers through the page cache every round. Margins
of 1, 1.5 and 2 GB on the device's budget read alike (20.9 tok/s); the
plan stopped at the host's 7 GB Reserve first (with 19 GB available,
the front was layers 0-10). A 6 GB Reserve held four more and the
front's pages were read from the drive every round: 2.7-5.2 tok/s. The
sporadic first runs at 6.5-7.6 were that at 7 GB: the head, held after
the layers, came out of the Reserve unchecked. It is held first now,
inside the plan's count. Each front layer costs ~2.8 ms a round on the
processor, ~1.6 on the device: a host with more memory available splits
lower and reads faster.

Two smaller levers were weighed and not built. A fused gate and up for
the experts' check rounds: the IQ3 products are bound by their decoding
arithmetic (169 -> 145 us with the clock 1.2 -> 1.6 GHz), so fusing
saves an activation load, a dispatch and the combination, ~15-20 us a
layer, ~0.6 ms a round. Folding the layer's small steps: the ~13 of
them take ~150 us a layer; folding the adjacent pairs saves ~25-40 us,
~1 ms a round. Both below what alternated pairs resolve here.

The split follows the host's memory, session by session. Decided once,
at the first prompt, it held what the host had then, and a host with
less since read the processor's front from the drive. A 3 GB process
beside a run (15 GB available) showed what the plan must count: the
held layers are pinned, so the front's pages are what gives way --
split, 3.7 tok/s; the processor alone, 17.1. Every session's plan now
starts from the layers the engine holds, counting from one reading of
the host's memory adjusted by what it holds and gives back (memory the
device gives back reaches the host's count late, and asking again after
each layer gave every one back):

- holding another layer needs Reserve (7 GB) and the session's rooms
  (1.5 GB) past it, and room for the front's stacks and the prediction
  block's beside 2 GB more;
- a held split gives way only when short by more than 1 GB -- held to
  the edge, the next session found a gigabyte less (its rooms) and gave
  every layer back, their pages read from the drive again (6.7 tok/s);
- fewer than the least layers left, none held, the head neither.

With 17.9 GB available the split held from layer 15 in both sessions,
19.98 tok/s; with 15 GB, none, the processor's 16.5-17.0. A session
whose plan finds less than a split needs since reads on the processor.
Without a split a prompt still went the whole-device way, which under
that pressure read 44-55 tok/s against the processor's ~110. A plan
that finds the host too short of memory for a split (`Memory_Short`)
now sends the session's prompts and the prediction block's feed to the
processor as well, from that call on: the call's device path is decided
after the plan (it was decided before, and each session's first batch
of 512 ran whole on the device), and with no room for even the head and
the last layer nothing is held and given back. Three alternated pairs
beside a 3 GB process (15 GB available): prompt 107.9-114.4 tok/s
against the processor backend's 108.7-110.9, generation 17.1-17.6
against 17.1-17.5.

## 12. The updated MTP layer: three a round

Qwen published an updated MTP (prediction) layer for Qwen4-35B-A3B on
2026-12-07; unsloth's repository carries it as standalone `mtp-*` files
and grafted into its main GGUFs (MTP/graft_mtp.py, which patches a
downloaded file's `blk.40.*` bytes in place after checking both files'
sha256). The UD-IQ3_XXS first shard was patched so (the script's steps
with the standard library; 0.49 GB; the old bytes kept beside the
model); the second shard is unchanged upstream.

What the new layer keeps of a round of three, by position: 0.92 /
0.83 / 0.81 on the code prompt (the old one 0.95 for its single
proposal; its second and third used to be kept 45% and 15% as often as
the first). Three alternated pairs, Qwen4's default before (one a
round) against three a round above a draft floor:

| | one | three, floor 0.7 | three, floor 0.9 |
|---|---:|---:|---:|
| split, code | 19.36 | 23.48 | 23.63 |
| split, prose | 19.07 | 22.83 | 22.11 |
| split, 8,650-token document | 14.30 | 14.73 | 14.37 |
| processor, code | 17.16 | | 20.80 |
| processor, document | 15.48 | | 15.66 |

Three without a floor lost 6% on the document (its second and third
kept 59% and 50%); adapting from three grew rounds past the device's
ring and every such round went to the processor (1.4-6.2 tok/s), so a
round is now held to what the ring keeps (`Llama.Round_Most`). The
policy (Draft_Policy): three a round, floor 0.7 on the device, 0.9 on
the processor.


### Refused device calls and CPU fallback

A device call refused before its first layer finishes hands the batch back to the CPU. The session now brings
all live trunk and prediction states home, then releases the pinned matrix copies, cache and state room. Keeping
those weights pinned while the CPU reads the same model can force repeated disk reads on a shared-memory GPU.
That session continues on the CPU without retrying its device calls or output head. A fresh session may plan a
new split using the current available memory.

Cleanup runs after the read-ahead worker has joined. It preserves the logical split boundary and any already
computed next-batch front, so fallback does not repeat those state updates or discard live device states.
The existing split-memory regression now forces a refusal, checks that pinned weights are released and CPU logits
are preserved, and checks a fresh successful session. The read-ahead regression covers refusal after a successful
device token, both overlapping and sequential continuation, copied live states and identical resulting rows.
No arithmetic, numerical tolerance, execution budget or task authority is changed.

Confirmed native device loss is tracked separately from a wait timeout. If every live state already has a current
host copy, Qwen4 closes the lost ordinary context and its allocations before continuing on the CPU. A fresh
session on that prepared model also uses the CPU's 512-row batch bound while device execution is unavailable.
A host copy behind the lost device cannot be recovered and returns the typed stalled-device error. A timeout
alone retains its buffers, and an exclusive context can only be released by its owner's lease. Regression
coverage exercises these boundaries with an idle test engine; it does not damage the physical GPU.

Queued CPU fronts retain their logical split when the lost device has been retired. They continue through the
remaining CPU layers even beyond dense attention, where the closed device no longer advertises selection. The
CPU read-ahead worker never retires the device itself; its owning caller does so after the worker has joined.
The regression prepares a real front through the existing evaluator, checks both loss timings against a CPU
reference, and keeps the existing numerical tolerance. A separate earlier lifecycle failure remains retained.

### Measuring Qwen4 draft length and index traffic

Use the same GGUF, prompt, context size, temperature and backend for both
runs. Omit the draft option for the baseline. A numeric length overrides
the confidence floor and would change two variables at once.

```
bin/model_runner run MODEL.gguf --prompt-file prompt.txt --max-tokens 128 \
  --temperature 0 --show-stats --no-cache
bin/model_runner run MODEL.gguf --prompt-file prompt.txt --max-tokens 128 \
  --temperature 0 --show-stats --no-cache --draft-tokens adaptive
```

The experimental mode keeps automatic draft selection. When Qwen4 drafts
from its own block, it starts with up to three proposals and keeps the
usual confidence floor. After warmup, it estimates tokens per unit time
from verified proposals and elapsed round times. It samples shorter rounds
and requires a 5% estimated advantage to switch between measured lengths.
The existing plain-step probe can suspend drafting. The session ring still
bounds verification. Seeded sampling skips the timing experiment.

The QSA line reports raw and pooled key storage in bytes. Host storage is
allocated for the session capacity plus the prediction cell. The device
peak is the largest index layout reserved since reset. Uploads and downloads
count successful logical copies of these rows, including copies during cache
growth. Shared memory can make physical bus traffic different. The numbers
exclude attention KV, scratch, model weights and allocator padding.

For long prompts record the reported prompt token count, time to first
token, generation rate, end reason and whether a planted fact was recovered.
A large context setting alone only tests capacity. Qwen4 uses dedicated
attention buffers. Its device plan accounts for both cache copies and the
index in the state room. The generic paged cache does not page those buffers.

#### Local CPU check on 2026-12-16

Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS, six CPU workers, context 512,
temperature zero, 96 generated tokens, no prompt cache. The prompt was
“Write a complete Ada 2022 package for a bounded stack of integers, with a working example.”

| Run order | Mode | Generation tokens/s | Proposed | Accepted |
|---|---|---:|---:|---:|
| 1 | default | 8.11 | 73 | 58 |
| 2 | adaptive | 14.75 | 70 | 58 |
| 3 | adaptive | 14.72 | 70 | 58 |
| 4 | default | 14.27 | 73 | 58 |

All four outputs had the same SHA-256 digest
`6418a7b5f1f2915840e2feb4012ec134aaf4d792d873ee69b8d7d21b8477c3ea`.
Each session reported 3,610,112 host index bytes and zero device bytes.
The first run included cold file pages and the build was active during
this comparison. These observations check output and proposal counts.
They do not establish a speedup or measure solution quality.

#### Local long-prompt check on 2026-12-16

The same model ran with `--backend device --context-size 33024 --temperature 0
--max-tokens 64 --no-cache --show-stats --draft-tokens adaptive`. The host
used seven workers and the device was an AMD Radeon 780M (RADV PHOENIX).
The run reported CPU as the backend and 2,035 whole device layers.

The prompt began with “Read the following log and remember the access label.”
Each of 2,976 lines contained “Record 0001: all clear.” with the number
incremented and padded to four digits. Immediately before record 1488
the line “The access label is TULIP-7941.” appeared. The prompt ended
with “What is the access label? Reply only with the label.”

The model returned TULIP-7941 and stopped at EOS. It evaluated 32,781
prompt tokens in 288.162 s (113.76 tokens/s), then generated 23 tokens in
2.021 s (11.38 tokens/s). It accepted 17 of 22 proposals. QSA storage
was 232,494,592 bytes on the host and the same at device peak. Logical
copies totalled 3,584 bytes uploaded and 20,971,520 bytes downloaded.
This is one recall case on repetitive text. No longer context was tested.

### Layer placement and precision

The split planner evaluates a candidate boundary using only the full
attention layers on its device side plus the prediction block. Each
attention layer assigned to the host removes its KV rows from both
device cache buffers and its raw and pooled index rows from device state.
The CPU retains its original layout for checkpointing and fallback.
A copy between the two layouts subtracts the number of host attention
layers from the device layer index. The model's logical order is unchanged.

This is tiering by layer. The split stays fixed for the session and no
individual token pages migrate between tiers as they age. The host still
needs enough address space for the full session. A million-token run
does not follow from these savings alone.

### Bounded repetition recovery

For a single buffered reply, use a command such as

```
bin/model_runner run MODEL.gguf --prompt-file prompt.txt --max-tokens 1024 --output-json --loop-retry
```

The first attempt watches complete lines inside a thought. A trimmed
line must contain at least 20 bytes and occur at least four times in the
same thought, with at least 512 bytes of thought text seen. Ordinary
answer lines are ignored. On detection, if any tokens remain, the runner
discards the buffered text, resets the target and any draft session and
replays the original prompt once. The retry uses a history of at least
128 tokens and raises the DRY multiplier and presence penalty to at least
1.0. The second answer is final even if it loops. A replay can cost an
extra prompt evaluation. The reported reply timing covers the returned
attempt and discarded_seconds includes the discarded attempt's prompt
and generation times.

### Cold 64K recall with the compact split on 2026-12-16

The 35B model and AMD Radeon 780M used for the 32K case ran with
`--context-size 66048` and the original Q4_K prediction stacks.
The synthetic log contained 5,955 numbered records. Before record 2978
the planted line read “The access label is MAPLE-2864.” The final answer
was MAPLE-2864 and the model reached EOS.

| Observation | Result |
|---|---:|
| Actual prompt tokens | 65,549 |
| Prompt evaluation | 1,038.559 s (63.12 tokens/s) |
| Generated tokens | 21 |
| Generation | 11.850 s (1.77 tokens/s) |
| Proposals accepted | 15 of 21 |
| Device context bytes | 2,840,635,392 |
| Host QSA bytes | 464,983,552 |
| Peak device QSA bytes | 295,898,624 |
| QSA bytes uploaded / downloaded | 7,680 / 41,943,040 |

Seven attention slots on the device instead of eleven at this capacity
remove four sets of 66,049 cells. Each cell has 512 keys and 512 values
at four plus two bytes per element for the two device buffers. The layout
therefore avoids 1,623,220,224 KV bytes and 169,084,928 index bytes,
about 1.67 GiB combined. This calculation compares logical layouts at
the same capacity and excludes allocator headroom and weight placement.

The 64K run overlapped compilation and another model run. Its timing
cannot establish a throughput change. Recall was tested at one position
in one synthetic prompt.

### Split recall and drafting comparison on 2026-12-29

The merged CLI at `1f44bdf1` ran Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS on the
Radeon 780M (RADV PHOENIX) with seven CPU workers. Statistics reported
the CPU backend and confirmed device work. Each invocation used
`--backend device --threads 7 --temperature 0 --max-tokens 64 --no-cache
--show-stats --output-json` with a prompt file and the capacity below.
The fixed baseline omitted `--draft-tokens` to retain the confidence floor
and three-proposal limit. Adaptive added `--draft-tokens adaptive`.

The table follows run order. Each pair used byte-identical copies of the
numbered log described above. For 128K, use 11,757 records with a minimum
of four digits and insert “The access label is CEDAR-6073.” before record
5879. All five runs returned the expected label and reached EOS. The full
generated text matched within each pair.

| Prompt tokens | Capacity | Draft | Prompt seconds | Reply tokens | Reply seconds | Reply tokens/s | Accepted / proposed |
|---:|---:|---|---:|---:|---:|---:|---:|
| 32,781 | 33,024 | Fixed | 237.562 | 23 | 1.723 | 13.35 | 17 / 22 |
| 32,781 | 33,024 | Adaptive | 239.113 | 23 | 1.839 | 12.51 | 17 / 22 |
| 65,549 | 66,048 | Adaptive | 661.703 | 21 | 1.773 | 11.85 | 15 / 21 |
| 65,549 | 66,048 | Fixed | 661.657 | 21 | 1.766 | 11.89 | 15 / 21 |
| 131,129 | 132,096 | Fixed | 1,761.295 | 21 | 6.000 | 3.50 | 16 / 21 |

Each mode ran once per tested size. These short replies establish recall
at one position per prompt. They provide too few rounds to judge sustained
adaptive performance. Keep fixed drafting as the default.

| Capacity | Device context bytes | Host QSA bytes | Peak device QSA bytes | Uploaded / downloaded bytes |
|---:|---:|---:|---:|---:|
| 33,024 | 1,826,150,400 | 232,494,592 | 190,222,848 | 3,584 / 20,971,520 |
| 66,048 | 2,840,635,392 | 464,983,552 | 295,898,624 | 7,680 / 41,943,040 |
| 132,096 | 4,869,623,808 | 929,961,472 | 507,251,712 | 15,872 / 83,886,080 |

Both modes reported the same storage and transfer counts at 32K and 64K.
At 128K the GPU held six of eleven attention slots. Using the 64K layout
calculation above, the five omitted slots avoid 5 × 132,097 × 1,024 × 6
= 4,058,019,840 KV bytes and 422,709,760 index bytes. This estimates
4.17 GiB of logical device storage saved at equal capacity. Actual
allocator overhead and total system memory use can differ.

### One device KV buffer at 128K on 2026-12-29

Qwen4's sparse attention reads binary32 KV rows. The dense prefix can
read those same rows using the existing binary32 batch and token kernels.
For split sessions of at least 131,072 positions, the runner now omits
the binary16 copy when the GPU supports QSA, head width is at most 256,
and all device attention layers including the prediction block use the
index. An existing paired cache stays paired. The admission budget still
allows both buffers, leaving the savings available to the OS for mapped
weights on a shared-memory GPU.

The dense prefix can round differently. The split test compares logits
with the CPU through a dense batch, a single token, the first selection,
a rewind and a session switch. It checks the device allocation and the
restoration of attention preferences.

The fixed 128K recall case above ran again before and after the change,
using the same prompt (SHA-256
`000d39eb216161e612e380efef2125981ac3fdbee5b2ee08a0b4010fca9c7495`).
All three instrumented runs kept 7,257,768,448 bytes of weights on the
device, used 507,251,712 peak device QSA bytes and generated the same
21 tokens. Each retrieved CEDAR-6073, accepted 16 of 21 proposals and
reached EOS.

| Device KV layout | Context bytes | Prompt seconds | Reply seconds | Reply tokens/s |
|---|---:|---:|---:|---:|
| Binary32 and binary16 | 4,869,623,808 | 2,370.404 | 2.543 | 8.26 |
| Binary32 only | 3,246,415,872 | 1,706.647 | 1.957 | 10.73 |
| Binary32 only, repeat | 3,246,415,872 | 1,686.895 | 6.239 | 3.37 |

The measured reduction was 1,623,207,936 bytes (1.51 GiB), one third
of the device KV allocation. Both single-buffer runs processed the
prompt faster than either paired run. Reply throughput varied widely
with both layouts, including the earlier paired result of 3.50 tokens/s.
These short replies do not establish a sustained generation speedup.

At the transition to generation, batches below 64 positions use the CPU
prediction block. Drafting reads the first 65,536 rows of the tiled
output head on the CPU. Sampling process counters every 100 ms showed
7,481, 3,533 and 2,980 major faults in the last five seconds of the
three runs respectively. Those windows include teardown and cover
different fractions of each reply. Total process reads were about
135, 139 and 131 GB. Paging may contribute to stalls, but the counters
cannot identify which weights faulted or explain the timing spread.

### CPU weight faults during 128K generation on 2026-12-29

Three traced runs of the fixed 128K case above returned CEDAR-6073,
accepted 16 of 21 proposals and generated 21 tokens in seven rounds.
Each used the same single-buffer executable (SHA-256
`935c87e15e1c06efa780acf74ff0a1190ce7305820fedbba9d792688d420a297`).

| Reply seconds | Tokens/s | Major faults during reply | In the fused Rows_Grid kernel |
|---:|---:|---:|---:|
| 2.609 | 8.05 | 4,664 | 3,158 |
| 2.719 | 7.72 | 4,535 | 3,190 |
| 26.123 | 0.80 | 5,704 | 4,205 |

Linux perf recorded user-space major faults across the runner's threads
with data addresses and instruction pointers. Execution breakpoints
marked the two clock reads around generation and each Draft_Round entry.
For this binary the image offsets were 0x1565b46, 0x1565b93 and 0x1551140.
Recheck them in the disassembly after rebuilding.

Only the third trace verified tensor attribution. The first two had
unreliable mapping or clock alignment. Use `--clockid mono` with
monotonic timestamps on `/proc/PID/maps` snapshots. The runner reopens
the first shard at a different address after startup. Both shard mappings
remained stable throughout the third reply. For each fault, add the
mapping's file offset to the address relative to its start, then look up
the tensor using the shard's aligned GGUF data start and tensor offsets.

| Fault location in the third reply | Major faults |
|---|---:|
| CPU trunk experts, layers 0–20, down / gate / up | 1,554 / 1,503 / 1,148 |
| Output head | 518 |
| Per-layer token embeddings | 464 |
| Prediction block experts, layer 40 | 314 |
| Other prediction block weights | 18 |
| Token embeddings | 10 |
| Outside the GGUF mappings | 175 |
| Total | 5,704 |

All 4,205 fused kernel faults mapped to trunk experts (73.7% of reply
faults). They recurred across all seven rounds, with 846, 716, 1,032,
487, 357, 151 and 616 faults respectively. The output head incurred
511 of its 518 faults in the first round. Both embedding tables faulted
in Decode_Blocks.

The first experiment to try is bounded read-ahead for the selected CPU
experts as soon as routing determines their indices. Measure round times
and bytes read as well as faults. The slowest reply took about ten times
as long as the fastest with only 22% more faults. Fault counts alone
cannot assign the elapsed time to individual tensors or explain that gap.

### Read-ahead for routed CPU experts on 2026-12-29

After routing, the CPU worker pool asks Linux to read the selected
experts' gate, up and down slices before workers multiply them. Each
mixture call requests at most 32 experts and 32 MiB of tensor data.
Verification can call the mixture separately for each position. The
runner skips device-resident experts and the prediction block. The
advice changes neither the stored weights nor the calculation.

The initial version enabled hints for split Qwen4 sessions with at least
131,072 positions of capacity and mixture batches of one to four rows.
On the 131,129-token prompt, 397 matrices stayed on the GPU, compared
with 418 in the earlier traces. The reply used 14,784 hints, took
3.022 seconds (6.95 tokens/s) and incurred 4,673 major faults, including
3,082 in CPU trunk experts. The seven rounds took 582, 423, 490, 372,
339, 432 and 384 ms. Process read bytes sampled every 50 ms rose by
about 801 MB during generation. The answer was CEDAR-6073 with 16 of
21 proposals accepted. The changed GPU placement and interrupted
control runs prevent a matched speed comparison at this length.

A shorter check used 2,123 prompt tokens at the same 132,096 capacity.
A temporary benchmark wrapper forwarded or suppressed multi-page
MADV_WILLNEED requests from the same executable. Both runs held
6,565,288,960 bytes of GPU weights, issued 15,456 requests and returned
the same 21 tokens.

| Hints | Reply seconds | Trunk expert major faults | Approximate reply reads |
|---|---:|---:|---:|
| Forwarded | 7.042 | 2,880 | 864 MB |
| Suppressed | 2.670 | 1,279 | 586 MB |

This pair shows a risk when a short prompt reserves a large cache.
The final version also requires more than 65,536 committed positions.
This cutoff is a precaution based on the earlier 64K results. The
measurements do not establish an optimal threshold or a speedup.

The final executable (SHA-256
`551e2f52a6eb47f6261b43d377c2f8292417ddb7922e1efbecfc8dfda2ab833d`)
ran both checks below with 132,096 positions reserved and 376 matrices
on the GPU. Perf counted calls at the madvise branch in Fetch_Soon.
All observed calls fell within the reply timer. Both answers were
correct and reached EOS after 21 tokens.

| Prompt tokens | Answer | Hints | Reply major faults | Reply seconds |
|---:|---|---:|---:|---:|
| 2,123 | CEDAR-6073 | 0 | 3,476 | 2.301 |
| 65,549 | MAPLE-2864 | 15,456 | 3,489 | 2.760 |

These runs verify activation on either side of the history cutoff.
The final 131,129-token rerun was interrupted during prompt processing.
