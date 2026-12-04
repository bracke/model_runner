# Qwen4 (`qwen4exp`) forward pass, as llama.cpp implements it

Implementation-ready specification for a CPU reimplementation. Everything below is
read from llama.cpp `master` as fetched on 2026-12-04 (last commit touching
`src/models/qwen4exp.cpp`: `74e7f44650e2`, 2026-12-03). File references are
`path:first-last` in that tree. Constants are the ones of the GGUF in hand
(arch `qwen4exp`, 41 blocks = 40 trunk + 1 MTP).

Notation: vectors are row-major, index 0 first. `x[a:b]` is elements `a .. b-1`.
`W·x` for a GGUF weight with ggml shape `{n_in, n_out}` means
`y[o] = sum_i W[o*n_in + i] * x[i]` (ggml `mul_mat`; the first ne is the
contiguous input dimension). All activations are f32.

```
RMSNorm(x, w)  = x * (1/sqrt(mean(x^2) + eps)) * w        eps = 1e-6   (ggml_rms_norm, ops.cpp:4230-4290)
L2Norm(x)      = x / sqrt(sum(x^2) + eps)                 eps = 1e-6   (models.h:14-18: rms_norm(eps/n) * 1/sqrt(n))
sigmoid(x)     = 1/(1+exp(-x))                                          (unary-ops.cpp:31-33)
silu(x)        = x * sigmoid(x)
softplus(x)    = x > 20 ? x : log1p(exp(x))                             (unary-ops.cpp:80-82)
sgn(x)         = x>0 ? 1 : x<0 ? -1 : 0                                 (unary-ops.cpp:7-9)
```

Norm gammas: every norm weight in the GGUF is used as a plain multiplier. The
converter already folded the zero-centred HF gammas to `1 + w` (HC norms per
`qwen4exp.cpp:374`; PLE and indexer norms `qwen4exp.py:206-210`; attention
q/k norms by the inherited Qwen3-Next rule `conversion/qwen.py:477-478`). The
GDN output norm `ssm_norm` is *not* offset (`qwen.py:477`). Do not add 1 again.

## 0. Constants and tensors

| symbol | value | GGUF key |
|---|---|---|
| `D` (n_embd) | 2048 | `embedding_length` |
| `HC` streams | 4 | `hyper_connection.count` |
| `R` HC low rank | 256 | `hyper_connection.low_rank` |
| `L` trunk layers | 40 (0..39); layer 40 = MTP | `block_count` 41, `nextn_predict_layers` 1 |
| full-attention layers | 3,7,11,...,39 (`(il+1) % 4 == 0`) | `attention.recurrent_layers` / `full_attention_interval` |
| attention heads / kv heads / head dim | 16 / 2 / 256 | |
| rope dims, base, sections | 64, 1e7, [11,11,10,0], IMROPE | `rope.*` |
| GDN: k heads `Hk`, v heads `Hv`, head dim `S` | 16, 32, 128 | `ssm.group_count`, `ssm.time_step_rank`, `ssm.state_size` |
| GDN conv kernel | 4 | `ssm.conv_kernel` |
| experts / used / expert ff / shared ff | 256 / 8 / 512 / 512 | |
| indexer heads / dim / top_k / compress ratio `P` | 4 / 128 / 2048 / 4 | `attention.indexer.*`, `attention.compress_ratios` |
| PLE layer, ngram `N`, heads/ngram, conv kernel `K`, row dim | 1, 3, 8, 4, 128 | `ple.*`, `embedding_length_per_layer_input` |

Hparam loading: `qwen4exp.cpp:26-173`. Notable derived values:
`ple_n_heads = (N-1)*heads_per_ngram = 16` (`:116`); the QSA pool size
`kpool = P = 4` and `indexer_kpool_by_order = true`, `select_tail = true`
(`:64-83`); `kq_scale = 1/sqrt(256)` because no `attention.scale` key is read
(`:1072`, generic loader `llama-model.cpp:1622-1780` does not read it);
`expert_weights_scale` is never read, stays 0, so no routing scale
(`llama-hparams.h:138`); `swiglu_clamp_exp` stays 0 (`llama-model.cpp:1688`);
no expert groups. Rope type IMROPE (`llama-model.cpp:3987`).

Tensors (ggml shape `{in, out}`; loader `qwen4exp.cpp:175-335`):

```
token_embd                    {2048, n_vocab}
output                        {2048, n_vocab}    (falls back to token_embd)
output_hc_norm                {2048, 4}   (= 8192 vector, stream-major: s*2048+i)
output_hc_down                {8192, 256}
output_hc_up                  {256, 8192}
per_layer_token_embd          {128, n_rows}      (n_rows >= max(offset[h]+vocab[h]))
per_layer_token_embd.scale    {1} optional f32   (FP8 table only; multiply gathered rows)

every layer il (0..40):
  hc_attn_norm, hc_ffn_norm   {2048, 4}
  hc_attn_up,   hc_ffn_up     {256, 8192}
  hc_attn_down_inject         {8192, 260}  rows 0..255 = down, 256..259 = inject
  hc_ffn_down_inject          {8192, 260}  (or separate *_down {8192,256} + *_inject {8192,4})
  ffn_gate_inp                {2048, 256}
  ffn_gate_exps, ffn_up_exps  {2048, 512, 256}   (or ffn_gate_up_exps {2048, 1024, 256}: gate rows first)
  ffn_down_exps               {512, 2048, 256}
  ffn_gate_inp_shexp          {2048}       (one output: a dot product)
  ffn_gate_shexp, ffn_up_shexp {2048, 512};  ffn_down_shexp {512, 2048}

linear (GDN) layers:
  attn_qkv_gate   {2048, 12288}  = [q 2048 | k 2048 | v 4096 | z 4096]
  ssm_beta_alpha  {2048, 64}     = [beta 32 | alpha 32]
  ssm_conv1d      {4, 8192}      w[k + c*4]
  ssm_a           {32}           already -exp(A_log)  (qwen.py:473-474)
  ssm_dt.bias     {32}
  ssm_norm        {128}
  ssm_out         {4096, 2048}

full-attention layers (and MTP layer 40):
  attn_q {2048, 8192}, attn_k {2048, 512}, attn_v {2048, 512}, attn_output {4096, 2048}
  attn_q_norm, attn_k_norm {256}
  indexer.q_proj {2048, 512}, indexer.k_proj {2048, 128}, indexer.q_norm, indexer.k_norm {128}

layer 1 only (PLE):
  ple_key {2048, 8192}, ple_value {2048, 2048}
  ple_norm_key, ple_norm_query, ple_norm_conv {2048, 4}  (= 8192 vectors)
  ple_conv1d {4, 1, 8192}   w[k + c*4]

layer 40 (MTP): nextn.eh_proj {4096, 2048}, nextn.enorm {2048}, nextn.hnorm {2048, 4},
  nextn.hc_head_norm {2048,4}, nextn.hc_head_down {8192,256}, nextn.hc_head_up {256,8192}
```

Head ordering in the GDN tensors: the converter reorders the 32 V heads from
HF's grouped order to *tiled* order (`qwen.py:505-737`, `_reorder_v_heads`) in
the v rows of `attn_qkv_gate`, the z rows, beta/alpha rows, `ssm_a`,
`ssm_dt.bias`, the v channels of `ssm_conv1d`, and the input columns of
`ssm_out`. Consequence for the GGUF: **v head `h` (0..31) pairs with k/q head
`h mod 16`** (ggml broadcast, `ops.cpp:11376-11381`: `iq1 = iv1 % neq1`).

## 1. Top-level forward (one token or a batch)

`qwen4exp.cpp:460-588`.

```
e      = token_embd[tok]                                   # [2048], no scaling
res    = [e, e, e, e]                                      # [4][2048]  hc_init (:499-505)
for il in 0..39:
    if il == 1: res = PLE(res, ple_emb)                    # section 5 (:514-516)
    (cur, inj) = HC_MIX(res, hc_attn_norm, hc_attn_down_inject, hc_attn_up)
    cur = il in FULL ? ATTN_QSA(cur, il) : GDN(cur, il)    # sections 3 / 2
    res = HC_COMBINE(res, cur, inj)
    (cur, inj) = HC_MIX(res, hc_ffn_norm, hc_ffn_down_inject, hc_ffn_up)
    cur = MOE(cur, il)                                     # section 4
    res = HC_COMBINE(res, cur, inj)
h_mtp  = flatten(res)                                      # [8192], input to MTP (:566)
(y, _) = HC_MIX(res, output_hc_norm, output_hc_down, output_hc_up, no inject)
logits = output · y                                        # no separate output norm (:576-587)
```

## 2. Hyper-connections

`build_hc_mix` `qwen4exp.cpp:360-428`, `build_hc_combine` `:430-458`; fused CPU
ops are equivalent (`ggml.h:2552-2579` doc of `dsv4_hc_pre_gated` /
`dsv4_hc_post` with `comb = NULL`). This is **not** DeepSeek-V4's Sinkhorn
mixer: no `hc_*_fn/base/scale`, no softmax, no comb matrix. It is a low-rank
per-element sigmoid gate plus a mean over streams; the residual streams are never
mixed with each other.

Residual layout: `res[s][i]`, `s` in 0..3, `i` in 0..2047; flat index
`s*2048 + i` (ggml `[n_embd, hc, T]`).

```
HC_MIX(res, w_norm[8192], W_di {8192,260}, W_up {256,8192}):
    for s in 0..3:  xn[s*2048 : (s+1)*2048] = RMSNorm(res[s], w_norm[s*2048 : (s+1)*2048])
    t    = W_di · xn                     # [260]
    t    = t * (1/HC)                    # scale BOTH parts by 0.25, before the split (:386)
    lo   = silu(t[0:256])                # [256]
    inj  = t[256:260]                    # [4]   (absent for the output head mixer)
    gate = W_up · lo                     # [8192]
    for i: mixed[i] = (1/HC) * sum_{s=0..3} xn[s*2048+i] * sigmoid(gate[s*2048+i])
    return (mixed [2048], inj [4])

HC_COMBINE(res, out [2048], inj [4]):
    for s: w_s = 2 * sigmoid(inj[s])     # centred on 1 (:439-440)
           res[s][i] = res[s][i] + w_s * out[i]
```

Notes:

1. The values that get gated and averaged are the *normed* streams `xn`, not
   the raw residual.
2. With separate `*_down` / `*_inject` tensors the math is identical: both
   outputs are multiplied by `1/HC` (`:391`, `:423`).
3. The head mixer (`output_hc_*`, and `nextn.hc_head_*` for MTP) is `HC_MIX`
   with no inject; its `mixed` output is what feeds `output` (`:577-587`).
4. The "260 = 256 + 4" split: 256 low-rank rows, then one inject scalar per
   stream.

## 3. Gated DeltaNet linear layer (30 layers)

`build_layer_attn_linear` `qwen4exp.cpp:1095-1225`, `build_qkvz` `:681-712`,
`build_norm_gated` `:714-724`, conv state `:1386-1417`, recurrence
`models/delta-net-base.cpp:287-319` and `:8-51`, CPU kernel
`ggml-cpu/ops.cpp:11294-11495`, conv kernel `ops.cpp:10081-10133`.

Input `x` [2048] (the HC-mixed vector). Per token:

```
qkvz = W_qkv_gate · x            # [12288]
mixed = qkvz[0:8192]             # conv channels: q 0..2047, k 2048..4095, v 4096..8191
z     = qkvz[8192:12288]         # [32 heads][128]
ba    = W_beta_alpha · x         # [64]
beta  = sigmoid(ba[0:32])
g     = softplus(ba[32:64] + dt_bias) * ssm_a          # ssm_a < 0, so g < 0; decay = exp(g)

# causal depthwise conv, kernel 4, over time, per channel c (ggml_ssm_conv)
#   conv_in[c] = [state[c][0], state[c][1], state[c][2], mixed_t[c]]   (oldest first)
#   y[c] = sum_{k=0..3} w[k + c*4] * conv_in[c][k]   (w[3] multiplies the current token)
#   new state[c] = [state[c][1], state[c][2], mixed_t[c]]
y = silu(y)                      # [8192]
q[h] = L2Norm(y[h*128 : h*128+128])            h = 0..15
k[h] = L2Norm(y[2048 + h*128 : ...])           h = 0..15
v[h] = y[4096 + h*128 : ...]                   h = 0..31   (no norm)

# recurrence, per v head h (0..31), using kq = h mod 16; S_h is 128x128, f32
S_h   = exp(g[h]) * S_h
d[j]  = (v[h][j] - sum_i S_h[i][j] * k[kq][i]) * beta[h]          j = 0..127
S_h[i][j] += k[kq][i] * d[j]
o[h][j] = (sum_i S_h[i][j] * q[kq][i]) * (1/sqrt(128))

# gated output norm (the ONLY numerical difference from Qwen3.5: sigmoid, not silu)
o[h] = RMSNorm(o[h], ssm_norm) * sigmoid(z[h*128 : h*128+128])
out  = ssm_out · concat_h(o[h])   # [4096] -> [2048]
```

Identical to Qwen3.5 / Qwen3.5-MoE (`models/qwen35moe.cpp:262-271`, `:374-465`)
except: (1) output gate is `sigmoid(z)` instead of `silu(z)` (`:719-723`);
(2) the conv state is read/written through `build_conv_state_at` because the
PLE layer keeps a second conv row (`:1384-1417`) — numerically the same as
`build_conv_state`. The recurrence update order is decay, then delta rule, then
read with `q` after the update. Scale `1/sqrt(S_v)` is applied inside the kernel
(`ops.cpp:11372`). Note the kernel keeps `S` transposed (`s_out[j*S+i] = S[i][j]`);
the formulas above use the mathematical `S[i][j]`.

State per sequence per GDN layer: conv `3 x 8192` f32 (the last 3 *pre-conv*
`mixed` vectors), recurrent `32 x 128 x 128` f32 (`llama-hparams.cpp:208-266`;
state types hard-coded F32, `llama-model.cpp:3481-3482`). Both start at zero.

## 4. Full-attention layer with QSA (10 trunk layers + MTP layer)

`build_layer_attn` `qwen4exp.cpp:1018-1093`, `build_qsa_sel` `:819-956`,
`build_attn_qsa` `:958-1016`, k-pool bookkeeping
`llama-memory-hybrid-idx.cpp:334-479` (layout), `:640-734` (which pools to
re-pool), `:750-1003` (inputs/masks), indexer op `ops.cpp:12721-12801`.

### 4.1 Q, K, V, gate

```
qf = W_q · x                     # [8192] = per head h: [q_h (256) | gate_h (256)] at offset h*512
q_h  = RMSNorm(qf[h*512 : h*512+256], attn_q_norm)            h = 0..15
gate = concat_h qf[h*512+256 : h*512+512]                      # [4096], head-major
k_g  = RMSNorm((W_k · x)[g*256 : g*256+256], attn_k_norm)      g = 0..1
v_g  = (W_v · x)[g*256 : ...]                                  no norm, no rope
q_h, k_g = ROPE(., pos)                                        # 4.2
```

### 4.2 Rope (IMROPE)

`build_rope` → `ggml_rope_multi`, mode IMROPE (40), n_dims = 64
(`llama-graph.cpp:1859-1880`, `llama-model.cpp:2938-2952`, CPU
`ops.cpp:6318-6560`). Text tokens carry positions `[p, p, p, 0]`
(`llama-batch.cpp:198-216`). With sections [11,11,10,0] the 32 rotated pairs
`i = 0..31` pick t/h/w by `i % 3` (`ops.cpp:6387-6397`); for text all three
equal `p`, so it reduces to plain NeoX rope:

```
theta_i = p * 1e7^(-2i/64)                       i = 0..31   (freq_scale 1, no YaRN unless set)
(x[i], x[i+32]) <- (x[i]cos - x[i+32]sin, x[i]sin + x[i+32]cos)
x[64:256] unchanged
```

For image tokens (positions `[t, y, x, *]`) the per-pair choice is: pair `i`
uses h-position if `i%3==1 && i<33`, w-position if `i%3==2 && i<30`, else
t-position (pair 30, 31 → t, h).

### 4.3 Attention core

The K cache stores `k_g` after norm and rope, V cache `v_g` (both in the cache
type, F16 by default). GQA: query head `h` reads kv head `h / 8` (ggml
`mul_mat` broadcast). For token at sequence rank `r`:

```
a_h = softmax_j( (q_h · k_{h/8, j}) / 16 + M[r, j] ) · v_{h/8, j}       # kq_scale = 1/sqrt(256)
out = W_o · ( concat_h a_h  *  sigmoid(gate) )                          # [4096] -> [2048]
```

`M` is the QSA mask from 4.4 (0 keep / -inf drop). It *replaces* the causal
mask (`:892-893`, `:1001-1007`). No softcap, no sinks.

### 4.4 QSA block selection

Ranks: in a single text sequence starting at position 0, the rank of a token is
its position. (In general `rank` is the index in the sequence's cells sorted by
(position, cell); several image cells can share a position — `kpool_rank`,
`hybrid-idx.cpp:369-375`.)

Pools: consecutive ranks `[4b, 4b+3]`, `b = 0,1,...`; a pool exists only once
all 4 members are present (`hybrid-idx.cpp:445-451`).

Indexer inputs per token (same `x` as Q/K/V):

```
k_raw = W_ik · x                    # [128] stored raw in the indexer cache (no norm, no rope) (:837-843)
qi    = W_iq · x                    # [512] = 4 heads x 128
qi_h  = ROPE(RMSNorm(qi[h*128 : h*128+128], indexer.q_norm), pos)   # rope only dims 0..63 (n_rot 64)
```

Pooled key of pool b (computed once, when the pool completes; re-pooled after a
sequence edit) (`:848-871`):

```
kp_b = ROPE( RMSNorm( (1/4) * sum_{m=0..3} k_raw[4b+m], indexer.k_norm ), pos(first member 4b) )
```

The pooled-key rope position is `[p, ext.y, ext.x, p]` of the first member
(`hybrid-idx.cpp:882-889`); for text `ext.x = ext.y = p`
(`llama-kv-cache.cpp:1189-1195`), so it is plain rope at `p_first`.

Scores and selection for token at rank `r` (`:873-956`, op `ops.cpp:12721-12801`):

```
nv      = floor((r+1)/4)                         # visible pools: b = 0 .. nv-1 (pool ends at or before r)
score_b = sum_{h=0..3} max(qi_h · kp_b, 0) * (1/sqrt(128))     for b < nv;  -inf otherwise
n_top   = min(n_pool_padded, 2048/4 = 512)
picked  = the n_top largest scores (unordered); picked pools with score -inf are dead
tail    = the (r+1) % 4 most recent ranks: r, r-1, ..., r-((r+1)%4)+1   (always kept)
keep(j) = j is a member of a live picked pool, or j in tail
```

`n_pool_padded = max(64, roundup(n_pools_of_seq + 1, 64))`
(`hybrid-idx.cpp:365-368`), always `> nv`, so padding only adds dead picks.

**Reduction to dense attention:** if `nv <= 512`, every visible pool is picked,
and pools `0..nv-1` plus the tail cover exactly ranks `0..r`. So QSA equals
ordinary dense causal attention for every token whose rank satisfies
`floor((r+1)/4) <= 512`, i.e. **for the first 2051 tokens of a sequence**
(`r <= 2050`). From rank 2051 on, only the 512 best-scoring complete pools plus
the 0..3-token tail are attended. Nothing else is force-kept: no sink, no local
window beyond the tail; a token that completes a pool (`(r+1)%4 == 0`) has an
empty tail and attends to itself only if its own pool is picked.

Storage precision (default context): raw indexer keys and pooled keys live in
the indexer KV cache with the attention cache's `type_k` (F16 default;
`hybrid-idx.cpp:50-70`, row layout `[raw 128 | pooled 128]`, the pooled slot is
in the row of the pool's *last* member). So `k_raw` is rounded to f16 before
pooling and `kp_b` is rounded to f16 before scoring. The mask added to scores is
f16 (0 / -inf). Query side stays f32.

## 5. MoE (every layer, including MTP)

`build_layer_ffn` `qwen4exp.cpp:1227-1281`, `build_moe_ffn`
`llama-graph.cpp:2409-2823`.

```
logits = W_router · x                       # [256]
p      = softmax(logits)                    # over all 256, f32
E      = indices of the 8 largest p         # argsort top-k
w_e    = p[e] / max(sum_{e in E} p[e], 6.103515625e-5)       # renormalised; no extra scale
y_e    = W_down_e · ( silu(W_gate_e · x) * (W_up_e · x) )    # SwiGLU, ff 512, no clamp
moe    = sum_{e in E} w_e * y_e
sh     = W_down_sh · ( silu(W_gate_sh · x) * (W_up_sh · x) )
gs     = sigmoid( ffn_gate_inp_shexp · x )  # scalar: dot product of the {2048} vector with x
out    = moe + gs * sh
```

With a merged `ffn_gate_up_exps`, rows `0..511` of each expert are gate,
`512..1023` up (`llama-graph.cpp:2613-2626`, gate is the first half).

## 6. PLE n-gram hash embedding (layer 1, before its attention mixer)

Hash: `llm_graph_input_qwen4exp_ple::set_input` `qwen4exp.cpp:1311-1382`;
predecessors `llama-kv-cache.cpp:2159-2215`; table gather `:1419-1440`; module
`build_ple` `:1442-1514`.

### 6.1 Hash (host-side integer arithmetic)

Constants: `N = 3`, `heads_per_ngram = 8`, 16 heads; `m[0..2]` = 
`ple.layer_multipliers` as **uint64** (`llama-hparams.h:412`); `offset[h]`,
`vocab[h]` = `ple.head_offsets` / `ple.head_vocab_sizes` (uint64 in the file,
narrowed to uint32); `eos = ple.eos_token_id`; `img = ple.image_token_id` if
present and non-zero, else `eos`.

For the token at position `p` with id `t0`:

```
ctx[0] = t0                           # an image/embedding position uses img; the token's own EOS does NOT cut
cut = false
for s in 1..2:
    t = cut ? NULL : token at position p-s in this sequence   # NULL if p-s < 0 or no cell
    cut = cut or t < 0 or t == eos
    ctx[s] = cut ? eos : t
for n in 2..3:
    mixed = (u64)ctx[0]*m[0] XOR (u64)ctx[1]*m[1] [XOR (u64)ctx[2]*m[2] if n==3]   # wrapping u64 multiply
    for g in 0..7:
        h = (n-2)*8 + g                        # n=2 -> heads 0..7, n=3 -> heads 8..15
        row[h] = (int32)(mixed mod vocab[h] + offset[h])
```

So an EOS among the predecessors replaces it and everything older by `eos`; a
missing predecessor (sequence start) behaves like EOS. Predecessors are the
tokens stored in the attention KV cells (`ext.tok`), including earlier tokens
of the same batch; image cells store `img` (`llama-kv-cache.cpp:1197-1205`).
Tokens shared by several sequences are rejected (`:1336-1339`).

### 6.2 Gather and module

```
emb = concat_{h=0..15} per_layer_token_embd[row[h]]     # [16*128 = 2048], head-major (:1431-1436)
emb *= per_layer_token_embd.scale  (only if that tensor exists)

key   = ple_key · emb                 # [8192]
value = ple_value · emb               # [2048]
for s in 0..3:
    kn[s] = RMSNorm(key[s*2048:...],  ple_norm_key[s*2048:...])
    qn[s] = RMSNorm(res[s],           ple_norm_query[s*2048:...])      # res = current residual streams
    a_s   = (kn[s] · qn[s]) / sqrt(2048)
    gate_s = sigmoid( sgn(a_s) * sqrt( max(|a_s|, 1e-6) ) )
    gv[s] = value * gate_s                                             # [2048]
    nc[s] = RMSNorm(gv[s], ple_norm_conv[s*2048:...])
# depthwise causal conv over time, kernel K=4, dilation N=3, per channel c of the 8192-vector nc:
conv[c](t) = sum_{k=0..3} w[k + c*4] * nc[c](t - (3-k)*3)        # taps at t-9, t-6, t-3, t
co = silu(conv)
res[s] = res[s] + gv[s] + co[s*2048 : (s+1)*2048]
```

Conv history (`:1482-1513`): the last `(K-1)*N = 9` vectors `nc` (8192 each,
pre-conv, f32) per sequence, in its own recurrent row
(`llama-hparams.cpp:283-290`, `llama-memory-recurrent.cpp:143-147`); zero at
sequence start. Each token appends its `nc` and drops the oldest, so a chunked
prefill equals a one-shot one.

## 7. LM head and MTP

LM head: `logits = output · HC_MIX(res, output_hc_*)` (section 1). There is no
final RMSNorm besides the mixer's own grouped norm.

MTP (`graph_mtp`, `qwen4exp.cpp:590-679`), one block at index 40, given the trunk
residual `h` (the flat `[8192]` `res` after layer 39, before the head mixer) and
the embedding `e` of the next token:

```
hn[s] = RMSNorm(h[s*2048:...], nextn.hnorm[s*2048:...])          s = 0..3
en    = RMSNorm(e, nextn.enorm)
res[s] = eh_proj · concat(en, hn[s])        # [4096] -> [2048]; first 2048 inputs = fc_embedding, last = fc_hidden
then one full block exactly as section 1 for il = 40 (QSA attention + MoE, HC mixers of layer 40, no PLE)
h_next = flatten(res)                        # feeds the next draft step
logits = output · HC_MIX(res, nextn.hc_head_*)
```

The MTP layer has its own attention + indexer cache in the draft context and no
recurrent layers (`llama-model.cpp:3461-3467`).

## 8. Tokenizer (`tokenizer.ggml.pre = "qwen4"`)

`llama-vocab.cpp:2585-2589`: `qwen4` uses the same pre-tokenizer regex as
`qwen35` (`:410-416`) and the same BPE, with one difference:
`ignore_merges = true`. In the BPE loop (`:739-742`), when a pre-tokenized
word is itself a vocabulary entry, it is emitted as that single token without
running merges. `clean_spaces = false` for both. The converter picks `qwen4`
when the HF `tokenizer.json` has `model.ignore_merges` (`qwen4exp.py:73-81`).
Regex (`:413`):

```
(?:'[sS]|'[tT]|'[rR][eE]|'[vV][eE]|'[mM]|'[lL][lL]|'[dD])|[^\r\n\p{L}\p{N}]?[\p{L}\p{M}]+|\p{N}| ?[^\s\p{L}\p{M}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+
```

## 9. State a CPU implementation must keep (per sequence)

1. GDN layers (30): conv history `3 x 8192` f32 (pre-conv `mixed`), state
   `32 x 128 x 128` f32.
2. PLE layer 1: conv history `9 x 8192` f32 (post-`ple_norm_conv` values).
3. Full-attention layers (10, + MTP layer in the draft context): K (normed,
   roped) and V per token, `2 x 256` each, F16 by default.
4. Indexer cache per full-attention layer: per token `k_raw` [128]; per
   complete pool one pooled key [128] (already normed and roped at the first
   member's position). F16 by default. A pool is (re)computed when its last
   member arrives; after a sequence edit (`seq_rm` etc.) every pool ending at or
   after the edit position is recomputed (`hybrid-idx.cpp:633-697`, edit rule at `:678-689`).
5. Token history (last 2 ids) for the PLE hash, with EOS/missing semantics of 6.1.
6. Pool grouping is by rank from the sequence's first cell, independent of
   batching; a rewind that truncates the sequence drops incomplete pools.

`rs_replay` (speculative rollback) only changes *when* pending GDN/conv inputs
are committed; it is mathematically identical (`delta-net-base.cpp:127-285`).
The Hadamard rotation of q/k/v (`qwen4exp.cpp:968-977`) is used only with
quantized KV caches and cancels out.

## 10. Open points (not pinned down)

1. **Top-k ties.** `ggml_top_k` on CPU is `std::partial_sort` with `>`
   (`ops.cpp:8906-8945`), not stable; after sorting it swaps slots 0 and 1. With
   more than 512 visible pools, pools whose scores tie at the 512th place
   (notably exact 0.0 scores, which occur whenever all four ReLU terms are 0)
   are chosen in an implementation-defined order. Same for MoE expert ties.
   Any deterministic tie rule is as faithful as llama.cpp itself.
2. **MTP positions and driver.** Which position the MTP block's rope/QSA uses
   and how `h`/next-token pairs are scheduled is decided by the speculative
   driver (`common/` / `llama-context.cpp`), not read here.
3. **HF names behind the `+1` folds.** The GGUF already holds folded gammas;
   whether HC norms are folded by the generic `norm.weight` rule or a
   qwen4exp-specific one was not traced. Irrelevant when reading this GGUF.
4. **Multi-image M-RoPE details** (image cells sharing a position, `rank` by
   cell order) are covered only as far as section 4.2/4.4 state; the vision
   tower (an unmodified Qwen3-VL ViT, `qwen4exp.py:288-291`) is out of scope.
5. **f16 rounding points** in section 4.4 assume the default `type_k = f16`;
   with `-ctk f32` they disappear, with a quantized `type_k` the indexer cache
   uses that type too.
