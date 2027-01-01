with System;
private with Ada.Finalization;
private with Model_Runner.Byte_Sources.Files;
private with Model_Runner.Expert_Cache;
private with Model_Runner.Panel_Cache;

with Interfaces;

with Model_Runner.Backend.CPU;
with Model_Runner.Byte_Sources;
with Model_Runner.Bytes;
with Model_Runner.Cancellation;
with Model_Runner.Clocks;
with Model_Runner.Errors;
with Model_Runner.GGUF.Containers;
with Model_Runner.Kernels;
with Model_Runner.Limits;
with Model_Runner.Memory;
with Model_Runner.Numerics;
with Model_Runner.Shares;
with Model_Runner.Progress;
with Model_Runner.Sampling;
with Model_Runner.Templates;
with Model_Runner.Tensors;
with Model_Runner.Text;
with Model_Runner.Tokenizer;

--  The supported Llama-compatible decoder-only profile.
--
--  The architectures this profile reads are listed in Architecture, and each
--  is selected by the general.architecture metadata value naming it. Nothing
--  infers an architecture from a file name, and no related family -- Mistral,
--  Mixtral, Gemma, Phi, Falcon and the rest -- is treated as compatible
--  without its own support contract.
--
--  A second architecture belongs here rather than in a profile of its own
--  when it is this shape with a difference, which is what Qwen2 is: the same
--  normalization, attention and feed-forward, plus a bias on each attention
--  projection and the other rotary pairing. One that differs in more than
--  that gets its own profile, because a profile that answers for everything
--  answers for nothing.
--
--  Rejected features. Attention sinks, cross-attention, multimodal
--  projections, recurrent state, unsupported normalization and unsupported
--  activations are rejected during preparation, before any evaluation.
--
--  Rotary scaling is implemented for the stretches a file can state as one
--  rule: none, linear, and yarn, together with the table of per-dimension
--  divisors a file writes when the schedule is not one number. What is
--  refused is a method that picks between two tables by how long the prompt
--  turned out to be, which makes the rotation depend on the sequence rather
--  than on the position.
--
--  Mixture of experts is implemented. A model that names an expert count
--  carries a router beside each layer's feed-forward block and a stack of
--  expert matrices instead of one; the router scores the experts for the
--  position being computed, the highest few are run, and their outputs are
--  summed in proportion to the scores the softmax gave them, renormalized
--  over the chosen few. Which experts run is decided per position, so this
--  is the one place where evaluating a batch is not evaluating a matrix
--  against many vectors at once.
--
--  What is not claimed there is a shared expert that runs for every position
--  beside the chosen ones, and a gate that is not a softmax. A model
--  carrying either is refused by name rather than run with the part that is
--  understood.
--
--  Sliding-window attention is implemented rather than rejected: a model that
--  names a window has each position attend to the window's worth of
--  positions ending at itself, and one that names none attends to everything
--  committed. The window is uniform across layers, which is what the key
--  means for a model that applies it to every layer; an architecture that
--  alternates windowed and full layers needs more than this and is not
--  claimed.
--
--  Staged ownership. Prepare acquires the tensor arena, the tokenizer and the
--  layer table into the Model object and only marks it ready once every stage
--  has succeeded. A failure at any stage releases everything acquired so far,
--  and a partially initialized model is never observable as usable.
--
--  Several sessions. A prepared model carries no per-evaluation state: the
--  activations, the normalized copies, the query and the key and value rows
--  all belong to the session, and the weights are read and never written. So
--  a model may have any number of sessions open at once, each with its own
--  context, and they do not see each other. What one model buys is the
--  loading and the memory: a second session on a model already prepared
--  costs its own cache and nothing else.
--
--  Anything that would write to the model is refused while a session is open
--  -- merging an adapter, closing the model -- which is what makes the
--  sentence above true rather than hopeful.
--
--  Task safety: a Model is immutable once prepared and may be read
--  concurrently. A Session holds mutable state and belongs to one task. Two
--  sessions may therefore be evaluated from two tasks, on a backend that
--  allows it: the processor backends do, each session bringing its own
--  worker pool, and the device backend does not -- it is one queue and says
--  so. Each session keeps the arithmetic the processor backend was told as
--  it opened, so two may run side by side in two arithmetics, and telling
--  the backend again changes only the sessions opened after.
package Model_Runner.Llama is
   --  The supported Llama-compatible decoder-only profile.

   --  IEEE binary32 model coordinate shared with Numerics.
   subtype Real is Model_Runner.Numerics.Real;
   --  IEEE binary64 accumulation coordinate shared with Numerics.
   subtype Wide_Real is Model_Runner.Numerics.Wide_Real;
   --  Checked tensor element count used for dimensions and offsets.
   subtype Element_Count is Model_Runner.Numerics.Element_Count;
   --  Contiguous binary32 coordinates indexed by tensor element position.
   subtype Real_Array is Model_Runner.Numerics.Real_Array;
   --  Tokenizer identity used for input and committed session tokens.
   subtype Token_Id is Model_Runner.Tokenizer.Token_Id;

   --  Architecture identifier this package implements. Never localized.
   --  The architectures this profile reads.
   --
   --  All of them are the same shape: RMS normalization, rotary encoding,
   --  grouped query attention and a gated feed-forward. Qwen2 adds a bias
   --  to each of the three attention projections; Qwen3 drops the biases
   --  again and normalizes each query and key head before the rotation;
   --  Qwen3_MoE is Qwen3 with its feed-forward block behind a router, which
   --  is a metadata prefix here and nothing else, because the mixture is
   --  read from the keys rather than from the name. Each belongs here rather
   --  than in a profile of its own because each is this shape with a
   --  difference.
   --
   --  Gemma is the same shape with three differences, and each is the kind
   --  that produces a plausible wrong answer rather than a refusal:
   --
   --    the normalization gain is one plus the stored weight, because the
   --    weights are trained around zero rather than around one -- read as
   --    llama reads them, every layer is scaled by roughly nothing;
   --
   --    the embedding row is multiplied by the square root of the embedding
   --    width before the first layer, which is a factor of about forty on a
   --    model of this size;
   --
   --    the feed-forward gate is a Gaussian error unit rather than a
   --    logistic one, which is close enough to SiLU to look right and
   --    different enough to be wrong.
   --  Gemma2 is Gemma with four more differences, and they are of the same
   --  kind: each is silent when missed. Two more normalizations a block,
   --  after each sublayer rather than before it; a bound on the attention
   --  scores and another on the logits, both applied as a scaled hyperbolic
   --  tangent; and a sliding window on every other layer rather than on all
   --  of them or none.
   --  Gemma3 keeps gemma2's two normalizations a block and drops its two
   --  bounds. What it adds is a rotation that differs by layer: five layers
   --  in six slide a window and turn on a base of their own, and the sixth
   --  attends to everything and turns on the model's. It normalizes query
   --  and key heads as Qwen3 does, which is the one difference here that was
   --  already written for something else.
   --  Phi3 is this shape with its projections written as two tensors rather
   --  than five: the queries, keys and values in one, and the gate and the
   --  up projection in another. Nothing about the arithmetic differs -- what
   --  differs is where the weights are, and a reader that took the first
   --  rows of a fused tensor for the whole of a projection would compute a
   --  model whose heads are somebody else's.
   --  Falcon is the first architecture here that is not this shape with a
   --  difference but a different arrangement of the same parts: it
   --  normalizes by centring rather than by root mean square and carries a
   --  bias for it, it runs attention and the feed-forward block from the
   --  same normalized input rather than one after the other, and its
   --  feed-forward has no gate -- one projection up, a Gaussian unit, one
   --  projection down. Its projections are fused as phi3's are.
   --  Bert is the first architecture here that does not generate. It reads a
   --  whole text at once and produces a state for every position of it, and
   --  three things follow from that which no decoder here has.
   --
   --  Its attention is bidirectional: a position sees every other position
   --  of the text, the ones after it as well as the ones before. Every other
   --  architecture here is causal, and the difference is not a parameter of
   --  attention but a fact about what the model was trained to be -- a bert
   --  read causally answers, and answers with an embedding that is quietly
   --  the wrong one.
   --
   --  It normalizes after the residual add rather than before the sublayer:
   --  LN(x + Attn(x)), where Gemma2 computes x + LN(Attn(x)). The parts are
   --  the same and the order is not, so this is a third arrangement beside
   --  the two already here rather than a flag on one of them.
   --
   --  And it learns three embeddings rather than one: a row for the token, a
   --  row for where the token is, and a row for which segment it belongs to,
   --  summed and normalized before the first layer. The position row is
   --  GPT2's, which is why there is no rotation anywhere in the model.
   --  Nomic_Bert is Bert's arrangement with three of its parts replaced. It
   --  rotates where Bert learns a row for the position, so it carries no
   --  position table at all; its queries, keys and values are written fused
   --  as Phi3 writes them; and its feed-forward is gated where Bert's is a
   --  single projection through a Gaussian unit. What it keeps is what
   --  makes Bert what it is: attention both ways, a normalization after
   --  each residual add rather than before each sublayer, a segment row
   --  beside the token's, and no projection to a distribution.
   --
   --  It carries no bias on any projection either -- only the two
   --  normalizations a block and the one over the embedding have one --
   --  which is why every bias here is asked for by architecture rather
   --  than taken if present.
   --
   --  @enum Llama Validated architecture profile identified externally as llama.
   --  @enum Qwen2 Validated architecture profile identified externally as qwen2.
   --  @enum Qwen3 Validated architecture profile identified externally as qwen3.
   --  @enum Qwen3_MoE Validated architecture profile identified externally as qwen3moe.
   --  @enum GPT_OSS Validated architecture profile identified externally as gpt-oss.
   --  @enum Gemma Validated architecture profile identified externally as gemma.
   --  @enum Gemma2 Validated architecture profile identified externally as gemma2.
   --  @enum Gemma3 Validated architecture profile identified externally as gemma3.
   --  @enum Phi3 Validated architecture profile identified externally as phi3.
   --  @enum Falcon Validated architecture profile identified externally as falcon.
   --  @enum Phi2 Validated architecture profile identified externally as phi2.
   --  @enum GPT2 Validated architecture profile identified externally as gpt2.
   --  @enum Bert Validated architecture profile identified externally as bert.
   --  @enum Nomic_Bert Validated architecture profile identified externally as nomic-bert.
   --  @enum Jina_Bert_V2 Validated architecture profile identified externally as jina-bert-v2.
   --  @enum Qwen35 Validated architecture profile identified externally as qwen35.
   --  @enum Qwen35_MoE Validated architecture profile identified externally as qwen35moe.
   --  @enum Granite Validated architecture profile identified externally as granite.
   --  @enum Olmo2 Validated architecture profile identified externally as olmo2.
   --  @enum Glm4 Validated architecture profile identified externally as glm4.
   --  @enum Starcoder2 Validated architecture profile identified externally as starcoder2.
   --  @enum Granite_MoE Validated architecture profile identified externally as granitemoe.
   --  @enum Stablelm Validated architecture profile identified externally as stablelm.
   --  @enum Gptneox Validated architecture profile identified externally as gptneox.
   --  @enum Internlm2 Validated architecture profile identified externally as internlm2.
   --  @enum Baichuan Validated architecture profile identified externally as baichuan.
   --  @enum Mpt Validated architecture profile identified externally as mpt.
   --  @enum Chatglm Validated architecture profile identified externally as chatglm.
   --  @enum Command_R Validated architecture profile identified externally as command-r.
   --  @enum Mamba Validated architecture profile identified externally as mamba.
   --  @enum Mamba2 Validated architecture profile identified externally as mamba2.
   --  @enum Rwkv6 Validated architecture profile identified externally as rwkv6.
   --  @enum Jamba Validated architecture profile identified externally as jamba.
   --  @enum Deepseek2 Validated architecture profile identified externally as deepseek2.
   --  @enum Mellum Validated architecture profile identified externally as mellum.
   --  @enum Qwen3_VL Validated architecture profile identified externally as qwen3vl.
   --  @enum Lfm3 Validated architecture profile identified externally as lfm3.
   --  @enum Qwen2_VL Validated architecture profile identified externally as qwen2vl.
   --  @enum Gemma4 Validated architecture profile identified externally as gemma4.
   --  @enum Inkling2_Loop Validated architecture profile identified externally as inkling2_loop.
   --  @enum DFlash Validated architecture profile identified externally as dflash.
   --  @enum Qwen4_Exp Validated experimental Qwen4 architecture with hyper-connections and sparse attention.
   type Architecture is
     (Llama, Qwen2, Qwen3, Qwen3_MoE, GPT_OSS, Gemma, Gemma2, Gemma3, Phi3,
      Falcon, Phi2, GPT2, Bert, Nomic_Bert, Jina_Bert_V2,
      Qwen35, Qwen35_MoE, Granite, Olmo2, Glm4, Starcoder2, Granite_MoE,
      Stablelm, Gptneox, Internlm2, Baichuan, Mpt, Chatglm, Command_R, Mamba,
      Mamba2, Rwkv6, Jamba, Deepseek2, Mellum, Qwen3_VL, Lfm3, Qwen2_VL,
      Gemma4, Inkling2_Loop, DFlash, Qwen4_Exp);

   --  Whether an architecture mixes linear attention -- a gated delta
   --  rule over a recurrent state -- into its stack, one full attention
   --  layer in every few. Qwen3.5 and Qwen3.6 do: three of every four
   --  layers keep no keys and values at all, only a state a position
   --  updates and a few positions' worth of projections for a short
   --  convolution. Named once because it decides what a session holds
   --  for a layer, what a position writes, and what a rewind can undo.
   --
   --  @param Item Architecture to ask about.
   --  @return True where some layers are linear rather than attending.
   function Hybrid (Item : Architecture) return Boolean
   is (Item in Qwen35 | Qwen35_MoE);

   --  Whether an architecture is a pure state-space model: every layer a
   --  selective scan over a recurrent state, no attention anywhere and no
   --  feed-forward block. Mamba is the first here. It keeps a state a
   --  session, like a hybrid's linear layers, but every layer rather than
   --  three in four, and its recurrence is Mamba's selective one rather
   --  than the gated delta rule. Mamba2 is the same kind: a selective scan
   --  every layer, but structured -- a scalar decay a head where Mamba's is
   --  a channel by a state, its B and C shared across the heads of a group,
   --  and a gated normalization before the projection out.
   --
   --  @param Item Architecture to ask about.
   --  @return True for a pure state-space model.
   function Pure_SSM (Item : Architecture) return Boolean
   is (Item in Mamba | Mamba2);

   --  Whether an architecture is Mamba's structured successor: the scalar
   --  decay a head, grouped B and C, and the gated normalization that tell
   --  its scan and its tensor shapes from Mamba's. Read where the two part.
   --
   --  @param Item Architecture to ask about.
   --  @return True for Mamba2.
   function Is_Mamba2 (Item : Architecture) return Boolean
   is (Item = Mamba2);

   --  Whether an architecture is RWKV: a pure-sequence model like the
   --  state-space ones -- every layer keeps a state and no attention reads a
   --  cache -- but its recurrence is neither a selective scan nor the gated
   --  delta rule. It shifts each token against the one before, mixes them
   --  through a linear-attention state a head, and runs a squared-ReLU
   --  channel mix in place of a feed-forward. Not Pure_SSM, which is the
   --  Mamba family alone.
   --
   --  @param Item Architecture to ask about.
   --  @return True for an RWKV architecture.
   function Is_RWKV (Item : Architecture) return Boolean
   is (Item = Rwkv6);

   --  Whether an architecture is Jamba: a hybrid that interleaves Mamba
   --  mixer layers with attention ones and a mixture of experts on some
   --  layers with a dense feed-forward on others -- Mamba's scan, ordinary
   --  attention and the mixture path stitched together, a block that is a
   --  mixer and a feed-forward like any transformer's rather than the
   --  mixer alone a pure state-space model is.
   --
   --  @param Item Architecture to ask about.
   --  @return True for Jamba.
   function Is_Jamba (Item : Architecture) return Boolean
   is (Item = Jamba);

   --  Whether an architecture is LiquidAI's LFM3: a stack of gated short
   --  convolutions with an attention layer every other layer. A
   --  convolution layer projects its input to three, B, C and x, convolves
   --  B times x over the last seven positions channel by channel, and
   --  multiplies the answer by C; an attention layer normalizes its query
   --  and key heads, scales each head's blend by the sigmoid of a gate of
   --  its own, and windows some layers. Every layer normalizes what its
   --  two halves give back before the residual takes them, as Gemma2 does.
   --
   --  @param Item Architecture to ask about.
   --  @return True for LFM3.
   function Is_Lfm3 (Item : Architecture) return Boolean
   is (Item = Lfm3);

   --  Whether a session of an architecture keeps a state no rewind walks
   --  back -- a hybrid's linear layers, LFM3's convolutions, Jamba's
   --  Mamba layers, every layer of Mamba and RWKV -- and so picks up a
   --  conversation's next turn at a checkpoint rather than anywhere it
   --  likes. Asking Hybrid for it left all but Qwen3.5's kind reading
   --  every turn's whole conversation again.
   --
   --  @param Item Architecture to ask about.
   --  @return True where a session keeps states.
   function Keeps_States (Item : Architecture) return Boolean
   is (Hybrid (Item) or else Pure_SSM (Item) or else Is_RWKV (Item)
       or else Is_Jamba (Item) or else Is_Lfm3 (Item));

   --  Whether an architecture attends through a compressed latent -- multi-
   --  head latent attention. DeepSeek-V2/V3: a position's keys and values
   --  are one low-rank vector each layer holds, up-projected a head at a
   --  time, and its rotation rides a slice of the head shared across the
   --  heads rather than a width of every one. It keeps a distinct query and
   --  key-value projection stage and its own score scale, and its mixture
   --  runs a shared expert beside the routed ones after a few dense layers.
   --
   --  @param Item Architecture to ask about.
   --  @return True for DeepSeek-V2/V3.
   function Is_MLA (Item : Architecture) return Boolean
   is (Item = Deepseek2);

   --  Whether a latent-attention model is read absorbed (see
   --  Configuration.Latent_Attention) on the processor as well: the device
   --  always reads it so (see Prepare). Set by the tests that check the
   --  absorbed reading.
   Absorb_Latent : Boolean := False;

   --  Whether an architecture normalizes after adding a sublayer to the
   --  residual rather than before handing the block its input.
   --
   --  Written once because it decides four things that are far apart: which
   --  normalization tensors a block carries, what the block is given, which
   --  side of the addition the gain falls on, and whether there is a final
   --  normalization at all. Named rather than listed at each, so a third
   --  architecture of this shape adds itself here.
   --
   --  @param Item Architecture to ask about.
   --  @return True where the normalization follows the residual add.
   function Normalizes_After (Item : Architecture) return Boolean
   is (Item in Bert | Nomic_Bert | Jina_Bert_V2);

   --  The identifier a file carries for an architecture.
   --
   --  @param Item Architecture to name.
   --  @return Lower-case identifier, as general.architecture spells it.
   function Architecture_Name (Item : Architecture) return String
   is (case Item is
         when Llama     => "llama",
         when Qwen2     => "qwen2",
         when Qwen3     => "qwen3",
         when Qwen3_MoE => "qwen3moe",
         when GPT_OSS   => "gpt-oss",
         when Gemma     => "gemma",
         when Gemma2    => "gemma2",
         when Gemma3    => "gemma3",
         when Phi3      => "phi3",
         when Falcon    => "falcon",
         when Phi2      => "phi2",
         when GPT2      => "gpt2",
         when Bert      => "bert",
         when Nomic_Bert => "nomic-bert",
         when Jina_Bert_V2 => "jina-bert-v2",
         when Qwen35     => "qwen35",
         when Qwen35_MoE => "qwen35moe",
         when Granite    => "granite",
         when Olmo2      => "olmo2",
         when Glm4       => "glm4",
         when Starcoder2 => "starcoder2",
         when Granite_MoE => "granitemoe",
         when Stablelm   => "stablelm",
         when Gptneox    => "gptneox",
         when Internlm2  => "internlm2",
         when Baichuan   => "baichuan",
         when Mpt        => "mpt",
         when Chatglm    => "chatglm",
         when Command_R  => "command-r",
         when Mamba      => "mamba",
         when Mamba2     => "mamba2",
         when Rwkv6      => "rwkv6",
         when Jamba      => "jamba",
         when Deepseek2  => "deepseek2",
         when Mellum     => "mellum",
         when Qwen3_VL   => "qwen3vl",
         when Lfm3       => "lfm3",
         when Qwen2_VL   => "qwen2vl",
         when Gemma4     => "gemma4",
         when Inkling2_Loop => "inkling2_loop",
         when DFlash => "dflash",
         when Qwen4_Exp => "qwen4exp");

   --  How a file says the states of a text should be reduced to one vector.
   --
   --  A bert file states this in `bert.pooling_type` and a decoder states
   --  nothing, which is what Pool_Unstated is for: absent and none are not
   --  the same answer, and a model that says none is a model whose states
   --  the caller is expected to pool for themselves.
   --
   --  @enum Pool_Unstated The file does not state a pooling choice; this differs from an explicit no-pooling request.
   --  @enum Pool_None Leave per-position states for the caller to consume or pool.
   --  @enum Pool_Mean Pool the text's position states by their mean.
   --  @enum Pool_Cls Use the classification-token state as the pooled representation.
   --  @enum Pool_Last Use the final position state as the pooled representation.
   --  @enum Pool_Rank Apply the model's reranking head to the pooled representation.
   type Pooling_Choice is
     (Pool_Unstated, Pool_None, Pool_Mean, Pool_Cls, Pool_Last, Pool_Rank);

   --  Validated architecture configuration.
   --  The largest block count a per-layer classification is kept for, which
   --  is the largest a model may have. A file deeper than this is refused
   --  where its layers are counted, before any of this is read.
   Max_Block_Count : constant := 512;

   --  Which layers of a mixed architecture are one thing rather than
   --  another -- Jamba's Mamba layers against its attention ones -- kept a
   --  layer so that the predicates that key a session's per-layer state can
   --  ask without the file in hand.
   type Layer_Flags is array (0 .. Max_Block_Count - 1) of Boolean;

   --  A count a layer, nought where the layer takes the model's.
   type Layer_Counts is array (0 .. Max_Block_Count - 1) of Natural;

   --  Architecture-specific parameters of the fixed looped text decoder.
   --  Layer ownership remains Configuration.Layers; Runtime_Layers counts
   --  independently cached visits. The loop end is exclusive.
   --  @field First_Layer First logical layer inside the repeated decoder loop.
   --  @field End_Layer Exclusive logical layer bound of the repeated decoder loop.
   --  @field Iterations Number of visits through the repeated decoder loop.
   --  @field Runtime_Layers Number of independently cached layer visits after expanding the loop.
   --  @field Block_Size Token block width declared by the looped decoder.
   --  @field Gate_Rank Rank of the low-rank gating projection.
   --  @field Relative_Width Number of learned relative-attention channels.
   --  @field Relative_Extent Supported extent of the learned relative-position representation.
   --  @field Convolution_Length Number of causal convolution positions retained by the decoder.
   --  @field Padded_Vocabulary Padded output-head width used by the model's tensor layout.
   --  @field Log_Scale_Floor Metadata floor for the attention log-scale parameter.
   --  @field QK_Clip Clamp magnitude applied to query and key activations.
   --  @field Relative_Clip Clamp magnitude applied to relative-attention terms.
   --  @field Log_Scale_Alpha Learned attention log-scale coefficient.
   --  @field Gate_Softcap Soft cap applied to the feed-forward gate projection.
   --  @field Up_Softcap Soft cap applied to the feed-forward up projection.
   type Inkling_Configuration is record
      First_Layer, End_Layer, Iterations, Runtime_Layers : Natural := 0;
      Block_Size, Gate_Rank, Relative_Width, Relative_Extent : Natural := 0;
      Convolution_Length, Padded_Vocabulary, Log_Scale_Floor : Natural := 0;
      QK_Clip, Relative_Clip, Log_Scale_Alpha : Real := 0.0;
      Gate_Softcap, Up_Softcap : Real := 0.0;
   end record;

   --  Qwen4's (qwen4exp) own shape, beside the fields of Configuration it
   --  shares with the rest: the hyper-connection streams and their rank,
   --  the gated delta rule's heads, the lightning indexer's, and the n-gram
   --  hash embedding (PLE) one layer reads. See
   --  docs/qwen4exp-forward-spec.md.
   type Qwen4_Multipliers is array (0 .. 2) of Interfaces.Unsigned_64;
   --  Maximum number of n-gram hash heads described by a Qwen4 model.
   Qwen4_Hash_Most : constant := 16;
   --  Per-head hash-table offsets or vocabulary sizes.
   type Qwen4_Hash_Heads is array (0 .. Qwen4_Hash_Most - 1) of Interfaces.Unsigned_64;
   --  Validated Qwen4-specific stream, recurrence, indexing and hash-embedding geometry.
   --  @field Ordinal Each trunk layer's index among the layers of its kind.
   --  @field Linear_Count Number of gated delta-rule trunk layers.
   --  @field Full_Count Number of full-attention trunk layers.
   --  @field Shared_Feed Width of the shared expert's feed-forward projection.
   --  @field Compress Key-pooling block size per attention layer, zero for linear layers.
   --  @field PLE_EOS End-of-text token that cuts the hash embedding's context.
   --  @field PLE_Image Image placeholder token for hash context.
   --  @field PLE_Multipliers Hash multipliers for the supported n-gram lengths.
   --  @field PLE_Offsets Per-head offsets into the hash embedding table.
   --  @field PLE_Vocab Per-head hash-table vocabulary sizes.
   type Qwen4_Configuration is record
      --  Residual streams and the low rank their mixer gates through.
      Streams, Stream_Rank : Natural := 0;
      --  Which trunk layers are linear (gated delta rule), and each layer's
      --  index among the layers of its kind; how many of each there are.
      Recurrent : Layer_Flags := [others => False];
      Ordinal : Layer_Counts := [others => 0];
      Linear_Count, Full_Count : Natural := 0;
      --  The trunk's layers and the prediction blocks past it, which the
      --  file carries and this evaluator does not run.
      Next_Blocks : Natural := 0;
      --  The gated delta rule's key heads, value heads, head width, the
      --  convolution's taps, and the inner (value) width.
      Key_Heads, Value_Heads, State_Size, Conv_Kernel, Inner_Size : Natural := 0;
      Shared_Feed : Natural := 0;
      --  The lightning indexer; and the block a full attention layer pools
      --  its keys by, nought for a linear layer.
      Indexer_Heads, Indexer_Width, Indexer_Top_K : Natural := 0;
      Compress : Layer_Counts := [others => 0];
      --  The block a selecting layer pools its indexer keys by, and how
      --  far the selective (QSA) attention is the plain causal one: every
      --  pool of Pool positions a position can see is picked while there
      --  are no more than Indexer_Top_K / Pool of them, which holds for
      --  the first Indexer_Top_K + Pool - 1 positions of a sequence --
      --  2,051 for Qwen4-35B-A3B. The file's context where no layer
      --  selects.
      Pool, Dense_Reach : Natural := 0;
      --  The n-gram hash embedding: the layer it is read before, the
      --  n-gram length, heads a length, the heads in all, the dilated
      --  convolution's taps, the width of a head's row, the end of text
      --  that cuts a context, the picture's stand-in, the hash's
      --  multipliers, and each head's offset into the table and size.
      PLE_Layer, PLE_Ngram, PLE_Per_Ngram, PLE_Heads, PLE_Kernel, PLE_Width : Natural := 0;
      PLE_EOS, PLE_Image : Natural := 0;
      PLE_Multipliers : Qwen4_Multipliers := [others => 0];
      PLE_Offsets, PLE_Vocab : Qwen4_Hash_Heads := [others => 0];
      --  The rotation's sections, read for the record: a text position
      --  turns every pair by the one position, plain split rotation.
      Sections : Model_Runner.Kernels.Rotary_Sections := Model_Runner.Kernels.No_Sections;
   end record;

   --  Parameters of the feature-conditioned Inkling DSpark drafter. The
   --  four taps identify target logical inputs; the final tap is normalized.
   type DSpark_Layer_Ids is array (Positive range 1 .. 4) of Natural;
   --  Validated feature-conditioned draft configuration bound to four target-layer taps.
   --  @field Target_Layers Logical target input taps; the final tap is normalized before drafting.
   --  @field Block_Size Number of positions in a configured draft block.
   --  @field Markov_Rank Low-rank width of the drafter's Markov-state representation.
   type DSpark_Configuration is record
      Target_Layers : DSpark_Layer_Ids := [5, 23, 41, 48];
      Block_Size : Natural := 0;
      Markov_Rank : Natural := 0;
   end record;

   --
   --  Every field is read from metadata through a typed accessor and range
   --  checked; the derived fields are checked for exact divisibility so that
   --  no later computation has to round.
   --  @field Kind Admitted model architecture governing tensor and execution contracts.
   --  @field Inkling Validated parameters for the fixed looped Inkling decoder.
   --  @field DSpark Validated feature-conditioned DSpark drafting parameters.
   --  @field Pairing Arrangement of coordinate pairs used by rotary position encoding.
   --  @field Context_Length Maximum context capacity admitted from model metadata and explicit stretch requests.
   --  @field Embedding Width of a token's hidden-state vector in elements.
   --  @field Feed_Forward Width of a dense layer's feed-forward projection.
   --  @field Layers Number of logical layers owned by the model.
   --  @field Heads Number of query attention heads.
   --  @field KV_Heads Number of key and value heads before query-head grouping.
   --  @field Value_Size Elements in one attention value head.
   --  @field Group_Size Number of query heads sharing one key/value head.
   --  @field Rotary Width of the attention-head slice rotated for position encoding.
   --  @field Vocabulary Number of admitted tokenizer and output-head token identities.
   --  @field Epsilon Normalization floor added before taking the square root.
   --  @field Rope_Base Base frequency used by ordinary rotary position encoding.
   --  @field Rope_Llama3_Factor Llama 3 rotary scaling factor applied during frequency preparation.
   --  @field Rope_Llama3_Low Low-frequency boundary of Llama 3's scaling transition.
   --  @field Rope_Llama3_High High-frequency boundary of Llama 3's scaling transition.
   --  @field Tied_Output Whether the output projection shares the token embedding weights.
   --  @field Logit_Cap Soft cap applied to final logits; zero disables the cap.
   --  @field Residual_Mul Architecture-specific residual scaling; zero selects the identity behavior.
   --  @field Attention_Mul Granite attention-score scale replacing the inverse square root of head width; zero
   --    selects the default.
   --  @field Logit_Mul Granite divisor applied to final logits; zero selects the identity behavior.
   --  @field Experts_Used Number of experts selected for one position in a mixture layer.
   --  @field Expert_Groups_Used Number of router groups selected before choosing individual experts.
   --  @field Gate_Limit Architecture-specific clamp applied to feed-forward gate activations.
   --  @field Key_Heads Number of key heads used by the state-space or hybrid mixer.
   --  @field Value_Heads Number of value heads used by the state-space or hybrid mixer.
   --  @field State_Size Per-head recurrent state dimension for the selected mixer.
   --  @field Conv_Kernel Number of convolution taps used by a state-space or hybrid mixer.
   --  @field Time_Rank Rank of the state-space time-step projection.
   --  @field Groups Number of state-space mixer parameter groups.
   --  @field Ssm_Heads Number of state-space or RWKV recurrent heads.
   --  @field Head_Dim Width of one recurrent head in elements.
   --  @field Decay_Extra RWKV6 data-dependent decay projection rank.
   --  @field Rescale_Every RWKV6 interval in layers between halvings of the residual output.
   --  @field Shared_Feed Width of a shared expert's feed-forward projection.
   --  @field Next_Layers Number of next-token prediction layers declared by the model.
   --  @field KV_Lora_Rank Latent rank used by the compressed key/value projection.
   --  @field Leading_Dense Number of initial dense layers before mixture-of-expert layers begin.
   --  @field MLA_Key Per-head query/key width before absorbed latent-attention projection.
   --  @field MLA_Value Per-head value width consumed by the output projection in latent attention.
   --  @field Local_Value_Size Value-head width used by windowed layers when it differs from the global width.
   --  @field Local_Rotary Rotated attention-head width used by windowed layers.
   --  @field Qwen4 Experimental Qwen4-specific geometry and hash-embedding configuration.
   type Configuration is record
      Kind            : Architecture := Llama;
      Inkling         : Inkling_Configuration;
      Qwen4           : Qwen4_Configuration;
      DSpark          : DSpark_Configuration;
      Pairing         : Model_Runner.Kernels.Rotary_Pairing :=
        Model_Runner.Kernels.Interleaved;
      Context_Length  : Natural := 0;
      Embedding       : Natural := 0;
      Feed_Forward    : Natural := 0;
      Layers          : Natural := 0;
      Heads           : Natural := 0;
      KV_Heads        : Natural := 0;
      --  Width of one query or key head, and of one value head. A file may
      --  state the two separately and they are then different numbers: the
      --  keys decide which positions a head reads and the values decide what
      --  it reads from them, and nothing requires those to be the same size.
      --  A file that states neither has both derived from the embedding
      --  width, which is what a model without the keys means.
      Head_Size       : Natural := 0;
      Value_Size      : Natural := 0;
      Group_Size      : Natural := 0;
      Rotary          : Natural := 0;
      Vocabulary      : Natural := 0;
      Epsilon         : Real := 0.0;
      Rope_Base       : Wide_Real := 10_000.0;

      --  How the model stretches the rotation to reach past the context it
      --  was trained on, and by how much. The default is the rotation as
      --  trained, which is what a model that says nothing means.
      Scaling         : Model_Runner.Kernels.Rotary_Scaling :=
        Model_Runner.Kernels.No_Scaling;

      --  Llama 3's rotary scaling, worked into per-dimension factors at
      --  load rather than ramped at use: the scale factor, and the low and
      --  high frequency factors that name the band it eases across. A model
      --  that does not use it leaves Rope_Llama3 false.
      Rope_Llama3        : Boolean := False;
      Rope_Llama3_Factor : Real := 1.0;
      Rope_Llama3_Low    : Real := 1.0;
      Rope_Llama3_High   : Real := 4.0;

      --  The context a rotary-scaled model was trained on, which Llama 3
      --  eases from and which LongRoPE chooses its long or short factor
      --  table by. Zero for a model that states none.
      Rope_Original      : Natural := 0;

      --  How the rotation deals a head's pairs among a position's three
      --  parts -- time, row and column -- where the model has three: the
      --  Qwen3.5 family states the count for each under
      --  rope.dimension_sections and deals them interleaved. None for
      --  every other model, whose positions have one part.
      Sections        : Model_Runner.Kernels.Rotary_Sections :=
        Model_Runner.Kernels.No_Sections;

      --  Whether that stretch was asked for rather than read.
      --
      --  It decides one thing: a model stretched by request may be opened
      --  at a context longer than the one it was trained on, and a model
      --  that was not may not. A file that states its own stretch has
      --  already stated the context that stretch reaches, so the two cases
      --  cannot be told apart by the stretch alone.
      Stretched       : Boolean := False;

      --  The context the file states, kept when a request raises the one a
      --  session may ask for, so that a report can say both.
      Trained_Context : Natural := 0;
      Tied_Output     : Boolean := False;

      --  Whether the model can turn a state into a distribution over tokens
      --  at all. False for Bert, which was trained to produce states and to
      --  stop there: it carries no output projection and ties none to its
      --  embedding table either.
      --
      --  A model without one is refused where a distribution is asked for,
      --  by name, rather than given a row of zeros or the embedding matrix
      --  read backwards. Both would be answers, and neither would be the
      --  model's.
      Has_Head        : Boolean := True;

      --  Whether a position may see only the positions before it. True for
      --  every architecture that generates, and false for Bert, which reads
      --  a whole text and lets every position see every other.
      --
      --  A field rather than a case on the architecture, because it is asked
      --  in the inner loop of both evaluators and in the shader, and because
      --  what it selects is a property of the model rather than of the name
      --  it goes by.
      Causal          : Boolean := True;

      --  How many segments the model learned a row for -- two, for the file
      --  that states them, and zero for a model with no segment embedding at
      --  all, which is every architecture here but Bert. Every position of a
      --  text embedded here belongs to segment zero: the second is what a
      --  sentence-pair task uses, and this program has no way to ask for one.
      Segments        : Natural := 0;

      --  What the file says its states should be pooled into a vector with,
      --  which is a thing a bert file states and a decoder does not. Read
      --  and reported rather than obeyed silently: a caller naming a pooling
      --  gets that one, and a caller naming none gets what the model was
      --  trained for instead of an average that may be nothing of the kind.
      Pooling         : Pooling_Choice := Pool_Unstated;

      --  How far back attention may look, in positions, counting the
      --  current one. Zero is no window at all: every committed position is
      --  visible, which is what a model without the key means.
      --
      --  A model with a window is not a model with a shorter context. The
      --  context is still the bound on how much may be held; the window is
      --  the bound on how much each position may see. Both are needed and
      --  they are not the same number.
      Window          : Natural := 0;

      --  The longest batch a windowed layer's cells are counted for, where
      --  it is shorter than the batch the model would take: a mixture
      --  whose matrices go whole on the device only with shorter batches
      --  keeps no cells for the longer (Prepare sets it). Nought for the
      --  model's own (Window_Margin).
      Window_Batch    : Natural := 0;

      --  Bounds on the attention scores and on the logits, as the scaled
      --  hyperbolic tangent the architecture states: a score of s becomes
      --  cap * tanh (s / cap), which leaves small values alone and holds
      --  large ones just under the cap. Zero for an architecture that
      --  states none, which is every one here but Gemma2.
      Attention_Cap   : Model_Runner.Numerics.Real := 0.0;
      Logit_Cap       : Model_Runner.Numerics.Real := 0.0;

      --  Granite's four scalar multipliers, which the architecture applies
      --  where a plain llama applies one. The embedding row is multiplied by
      --  Embedding_Mul before the first layer; each sublayer's output by
      --  Residual_Mul before it joins the residual; the attention scores by
      --  Attention_Mul in place of one over the root of the head width; and
      --  the final logits are divided by Logit_Mul. Zero for an architecture
      --  that states none, which is every one here but Granite, and the
      --  accessors that read them treat zero as the identity.
      Embedding_Mul   : Model_Runner.Numerics.Real := 0.0;
      Residual_Mul    : Model_Runner.Numerics.Real := 0.0;
      Attention_Mul   : Model_Runner.Numerics.Real := 0.0;
      Logit_Mul       : Model_Runner.Numerics.Real := 0.0;

      --  A factor on the attention scores past one over the square root of
      --  the head width: DeepSeek2 under YaRN squares its mscale -- one
      --  plus the file's yarn_log_multiplier times the log of the stretch --
      --  into the scores and leaves the rotation's magnitude at one, as the
      --  reference implementation does. One everywhere else.
      Score_Gain      : Model_Runner.Numerics.Real := 1.0;

      --  Command-R multiplies its final logits by Logit_Scale, where Granite
      --  divides by Logit_Mul; a separate field so neither reads as the
      --  other. Zero is the identity.
      Logit_Scale     : Model_Runner.Numerics.Real := 0.0;

      --  Whether the attention and the feed-forward run side by side from the
      --  layer's input rather than one after the other -- each normalizing
      --  that input with its own normalization and both adding to the
      --  residual, so a token passes through the layer's two halves at once.
      --  GPT-NeoX states this in `use_parallel_residual`; false is the
      --  sequential arrangement every other architecture here uses.
      Parallel_Residual : Boolean := False;

      --  How steeply a head's attention falls off with distance, for a model
      --  that learned no positions at all and is told where a token is by
      --  the scores instead. A score between positions i and j has
      --  slope * |i - j| taken off it, after the scale by one over the root
      --  of the head width and before the softmax, where slope is per head
      --  and follows from this number and the head count.
      --
      --  Zero for every architecture that rotates or learns a row for the
      --  position, which is every one here but Jina_Bert_V2. That one states
      --  no such key and the other runtime carries eight for it, so it is
      --  written here rather than read.
      --
      --  Bidirectional, because the model is: the distance is unsigned, so a
      --  position falls off as steeply forwards as backwards. That is what
      --  makes it different from the one causal models use, where every
      --  visible position is behind and the sign never comes up.
      Max_Bias        : Model_Runner.Numerics.Real := 0.0;

      --  MPT clamps its fused queries, keys and values to plus or minus
      --  this before attention where the file states it; zero, the default,
      --  is no clamp.
      Clip_QKV        : Model_Runner.Numerics.Real := 0.0;

      --  Whether the sliding window applies to some layers rather than to
      --  all of them: those Window_Layers names. Gemma2 and GPT-OSS
      --  alternate, Gemma3 windows five in six and OLMo-3 three in four,
      --  each with the last layer of a period seeing everything.
      Alternating     : Boolean := False;

      --  Which layers slide a window, where Alternating says some do and
      --  some do not. Filled from the period the file states, or the
      --  architecture's own where it states none, or from the layer-by-layer
      --  list a file states instead -- written once here, so that the
      --  window, the base a layer turns on and its stretch cannot follow
      --  two different patterns.
      Window_Layers   : Layer_Flags := [others => False];

      --  The base the windowed layers turn on, where it differs from the
      --  model's. Zero when every layer turns on the same one.
      Local_Base      : Wide_Real := 0.0;

      --  How many experts each layer holds and how many of them run for one
      --  position. Zero experts is a dense model: one feed-forward block per
      --  layer, no router, which is what a model without the key means.
      Experts         : Natural := 0;
      Experts_Used    : Natural := 0;

      --  Whether the chosen experts' gate weights are renormalized over the
      --  few that ran. Every mixture here does but the ones whose file says
      --  expert_weights_norm is false: those weight each expert by its own
      --  gate and let the shares sum to what they sum to.
      Renormalize_Experts : Boolean := True;

      --  A scalar the chosen experts' weights are multiplied by after they
      --  are renormalized, which the GraniteMoE family carries and states as
      --  expert_weights_scale. One when the file says nothing, which leaves
      --  the shares as the renormalization made them.
      Expert_Scale : Real := 1.0;

      --  Whether the router's scores become shares through a sigmoid a score
      --  rather than a softmax over them. The sigmoid is monotonic, so the
      --  same few are chosen either way; what differs is the weight each gets,
      --  its own logistic rather than its portion of the whole. False is the
      --  softmax every architecture here uses but the ones that state
      --  expert_gating_func is two.
      Sigmoid_Gate : Boolean := False;

      --  Experts chosen within groups, as DeepSeek-V2's large models and
      --  V3 state: the experts in Expert_Groups groups of equal size, each
      --  group scored by the sum of its two best selection scores, the
      --  Expert_Groups_Used best groups kept and the experts chosen among
      --  theirs alone. Nought, or every group used, chooses as without.
      Expert_Groups      : Natural := 0;
      Expert_Groups_Used : Natural := 0;

      --  The gate unit's two bounds, for an architecture that clamps it.
      --
      --  GPT_OSS does not use the plain sigmoid-weighted gate every other
      --  architecture here does. Its gate is held at a limit before the
      --  logistic, its up projection is held to the same limit either side
      --  of nought, and the logistic is taken at a steeper slope:
      --
      --     x = min (gate, limit)
      --     y = max (-limit, min (up, limit))
      --     out = x / (1 + exp (-alpha * x)) * (y + 1)
      --
      --  The one is added because this architecture's up projection is
      --  centred on nought rather than on one. Alpha of zero means the
      --  plain gate, which is every other architecture here.
      Gate_Alpha      : Model_Runner.Numerics.Real := 0.0;
      Gate_Limit      : Model_Runner.Numerics.Real := 0.0;

      --  Width of one expert's feed-forward block. A mixture-of-experts file
      --  may state this separately from feed_forward_length, because the two
      --  are different numbers: one expert is narrower than the dense block
      --  the model would have had. Equal to Feed_Forward when the file does
      --  not say, and unused by a dense model.
      Expert_Feed     : Natural := 0;

      --  The hybrid architectures' shape, all nought for the rest.
      --
      --  Every Linear_Every-th layer attends in full and the others are
      --  linear: a state of State_Size by State_Size a value head, updated
      --  by the gated delta rule from queries and keys over Key_Heads
      --  heads and values over Value_Heads, each State_Size wide, after
      --  a causal convolution Conv_Kernel positions long over the three
      --  projections at once. A full attention layer's query projection
      --  carries a gate beside each head, which scales the head's blend
      --  through a sigmoid. Shared_Feed is the width of the one expert
      --  every position of a mixture also goes through, gated by a
      --  sigmoid of its own; Next_Layers how many blocks past the stack
      --  the file carries for predicting the token after the next, which
      --  the stack itself never runs.
      Linear_Every    : Natural := 0;
      Key_Heads       : Natural := 0;
      Value_Heads     : Natural := 0;
      State_Size      : Natural := 0;
      Conv_Kernel     : Natural := 0;

      --  Mamba's widths: the inner width its projections work over, twice
      --  the model width, and the rank the time step is projected through
      --  before it is broadcast over the inner width. Nought for every
      --  other architecture.
      --
      --  Mamba2 splits the inner width into Heads of Head_Dim, and its B
      --  and C into Groups the heads share: a head decays by one scalar,
      --  and the heads of a group read the same B and C. Time_Rank carries
      --  the head count where Mamba2 states one -- the time step is a head
      --  and no longer a low-rank projection -- so Heads is read from it.
      --  Nought for Mamba, which is one head of the whole inner width.
      Inner_Size      : Natural := 0;
      Time_Rank       : Natural := 0;
      Groups          : Natural := 0;
      Ssm_Heads       : Natural := 0;
      Head_Dim        : Natural := 0;

      --  Whether Mamba normalizes the time step, B and C its ssm_x makes
      --  by root mean square before the scan, with no gain of its own:
      --  Falcon-Mamba states it (ssm.dt_b_c_rms), and carries no norm
      --  tensors -- Jamba's three norms, which have gains, are the same
      --  step with weights.
      Ssm_Unit_Norms  : Boolean := False;

      --  RWKV6's shape: the two low ranks its token shift and its decay are
      --  projected through -- data-dependent, a position at a time -- and
      --  how often the block's output is halved to keep the residual from
      --  growing without bound over the depth. Nought for every other
      --  architecture; RWKV6 reads its head count into Ssm_Heads and its
      --  head width into Head_Dim, as the state-space models do.
      Mix_Extra       : Natural := 0;
      Decay_Extra     : Natural := 0;
      Rescale_Every   : Natural := 0;
      Shared_Feed     : Natural := 0;
      Next_Layers     : Natural := 0;

      --  DeepSeek's multi-head latent attention. The query is projected
      --  through a low-rank latent of Q_Lora_Rank -- or straight where the
      --  rank is nought, as the lite models leave it -- and the keys and
      --  values through one of KV_Lora_Rank. A head's width (Head_Size)
      --  splits into the rotated slice (Rotary, shared across the heads)
      --  and the rest that is not rotated (Head_Size - Rotary); the value
      --  width (Value_Size) is its own. Leading_Dense layers run a dense
      --  feed-forward before the mixture layers begin, as DeepSeek's first
      --  few do.
      Q_Lora_Rank     : Natural := 0;
      KV_Lora_Rank    : Natural := 0;
      Leading_Dense   : Natural := 0;

      --  Whether the latent attention is read absorbed: the cache keeps a
      --  position's latent and rotated slice -- one key-value head, Head_Size
      --  the rank and the slice, Value_Size the rank -- and every query head
      --  reads it through its own key up-projection folded into the query,
      --  its blend taken back out a head through the value one. MLA_Key and
      --  MLA_Value are then the heads' own widths, the query's and what the
      --  output projection reads; nought otherwise, where Head_Size and
      --  Value_Size are those.
      Latent_Attention : Boolean := False;
      MLA_Key          : Natural := 0;
      MLA_Value        : Natural := 0;

      --  Jamba's mixers: true where the layer keeps a Mamba state, false
      --  where it attends. Read from the file's per-layer key-value head
      --  count -- nought heads is a Mamba layer -- and all false for every
      --  other architecture, whose layers are all of one kind.
      Mamba_Layer     : Layer_Flags := [others => False];

      --  LFM3's convolution layers: true where the layer convolves, false
      --  where it attends. Read, as Jamba's, from the per-layer key-value
      --  head count; all false for every other architecture.
      Conv_Layer      : Layer_Flags := [others => False];

      --  Gemma4's windowed layers' own head widths and rotated width,
      --  where they differ from the layers that see everything: its
      --  sliding layers' heads are half as wide as its global ones'. The
      --  cache keeps every layer's rows at the wider width, Head_Size
      --  and Value_Size above, and a narrower layer uses the front of
      --  each. Nought where every layer is one width, which is every
      --  architecture but Gemma4.
      Local_Head_Size  : Natural := 0;
      Local_Value_Size : Natural := 0;
      Local_Rotary     : Natural := 0;

      --  The first layer that keeps no keys and values of its own and
      --  attends over an earlier layer's instead: Gemma4's small models
      --  share their last layers' caches, a windowed layer reading the
      --  last windowed layer's before it and a global one the last global
      --  one's. Nought where every layer keeps its own.
      Shared_KV_From   : Natural := 0;

      --  The width of the embedding Gemma4's small models give each layer
      --  of its own beside the residual -- one row a token for all the
      --  layers, gated into each layer's output. Nought where there is
      --  none.
      Layer_Input      : Natural := 0;

      --  Gemma4's key-value heads a layer, where they differ from layer to
      --  layer: eight on the 12B's windowed layers and one on its global
      --  ones. Nought where a layer has the model's KV_Heads, which is
      --  every layer of every other architecture.
      KV_Counts        : Layer_Counts := [others => 0];
   end record;

   --  A layer's key width, as the layer reads it: the windowed layers'
   --  own where the architecture states them apart (Local_Head_Size),
   --  the model's otherwise.
   --
   --  @param Settings Configuration to read.
   --  @param Index Layer to ask about.
   --  @return The width.
   function Head_Of (Settings : Configuration; Index : Natural) return Natural
   is (if Settings.Local_Head_Size > 0 and then Settings.Window_Layers (Index)
       then Settings.Local_Head_Size else Settings.Head_Size);

   --  A layer's value width, as Head_Of says its key width.
   --
   --  @param Settings Configuration to read.
   --  @param Index Layer to ask about.
   --  @return The width.
   function Value_Of (Settings : Configuration; Index : Natural) return Natural
   is (if Settings.Local_Value_Size > 0 and then Settings.Window_Layers (Index)
       then Settings.Local_Value_Size else Settings.Value_Size);

   --  A layer's rotated width, as Head_Of says its key width.
   --
   --  @param Settings Configuration to read.
   --  @param Index Layer to ask about.
   --  @return The width.
   function Rotary_Of (Settings : Configuration; Index : Natural) return Natural
   is (if Settings.Local_Rotary > 0 and then Settings.Window_Layers (Index)
       then Settings.Local_Rotary else Settings.Rotary);

   --  A layer's key-value heads: its own count where the file states them
   --  a layer and they differ (KV_Counts), the model's otherwise.
   --
   --  @param Settings Configuration to read.
   --  @param Index Layer to ask about.
   --  @return The count.
   function KV_Heads_Of (Settings : Configuration; Index : Natural) return Natural
   is (if Settings.KV_Counts (Index) > 0 then Settings.KV_Counts (Index) else Settings.KV_Heads);

   --  How many query heads share a layer's key-value head.
   --
   --  @param Settings Configuration to read.
   --  @param Index Layer to ask about.
   --  @return The count.
   function Group_Of (Settings : Configuration; Index : Natural) return Natural
   is (if KV_Heads_Of (Settings, Index) = 0 then Settings.Group_Size
       else Settings.Heads / KV_Heads_Of (Settings, Index));

   --  The width of a row of the key cache and of the value cache: a
   --  layer's key-value heads by its head width, at the widest layer --
   --  every layer's rows are that wide, and a narrower layer uses the
   --  front of each. KV_Heads by Head_Size and by Value_Size everywhere
   --  but Gemma4.
   --
   --  @param Settings Configuration to read.
   --  @return The width.
   function Key_Row_Width (Settings : Configuration) return Natural;

   --  The width of a row of the value cache, as Key_Row_Width says the
   --  key cache's.
   --
   --  @param Settings Configuration to read.
   --  @return The width.
   function Value_Row_Width (Settings : Configuration) return Natural;

   --  The layer whose keys and values a layer attends over: its own, or
   --  for a layer past Shared_KV_From the last layer before that of its
   --  own kind -- the windowed one two before, the global one before.
   --
   --  @param Settings Configuration to read.
   --  @param Index Layer to ask about.
   --  @return The layer whose cache it reads.
   function Cache_Layer (Settings : Configuration; Index : Natural) return Natural
   is (if Settings.Shared_KV_From = 0 or else Index < Settings.Shared_KV_From then Index
       elsif Settings.Window_Layers (Index) then Settings.Shared_KV_From - 2
       else Settings.Shared_KV_From - 1);

   --  What the attention scores are scaled by before the softmax: one over
   --  the square root of the head's width, for every model but one.
   --
   --  Gemma 3's largest size scales by the width the embedding implies
   --  instead -- the embedding over the head count, 168 where its heads are
   --  128 wide -- which the reference states as query_pre_attn_scalar, and
   --  the file does not carry: nothing under gemma3. names it, so it is
   --  known the way the reference runtime knows it, by the model's depth.
   --  Sixty-two layers is that size and no other Gemma 3 has them.
   --
   --  @param Settings The model's configuration.
   --  @return The factor a score is multiplied by.
   function Score_Scale (Settings : Configuration) return Real;

   --  A query head's width as its projection makes it, and a head's blend
   --  as the output projection reads it: Head_Size and Value_Size, but for
   --  absorbed latent attention, whose attention reads the latent and whose
   --  heads are MLA_Key and MLA_Value wide on either side of it.
   --
   --  @param Settings The model's configuration.
   --  @return Elements a query head holds.
   function Head_Query_Width (Settings : Configuration) return Natural
   is (if Settings.Latent_Attention then Settings.MLA_Key else Settings.Head_Size);

   --  Return the coordinate width of one output-head blend, including absorbed latent attention.
   --  @param Settings The model's configuration.
   --  @return Elements a head's blend holds.
   function Head_Blend_Width (Settings : Configuration) return Natural
   is (if Settings.Latent_Attention then Settings.MLA_Value else Settings.Value_Size);

   --  Whether a block past the stack drafts on an architecture: where its
   --  layer is the shape Draft_Next and Feed_Next compute -- normalized
   --  attention with no biases, its heads normalized or not, and a gated
   --  feed-forward or a mixture -- and nothing they leave out. A block on
   --  any other architecture -- multi-head latent attention, biases, the
   --  norms after a sublayer, the halves side by side -- is counted apart
   --  from the stack, as the file counts it, and not drafted from: drafted
   --  from, its proposals were rows the layer does not make, or the round
   --  refused.
   --
   --  @param Kind Architecture to ask about.
   --  @return True where its block drafts.
   function Block_Drafts (Kind : Architecture) return Boolean
   is (Kind in Llama | Qwen3 | Qwen3_MoE | Qwen3_VL | Mellum | Qwen35 | Qwen35_MoE);

   --  Whether an architecture's linear layers read one state, never a
   --  slot of a ring: the Mamba family, RWKV6 and Jamba scan the state
   --  where it lies, so a session of one keeps no ring and is rewound
   --  only to the front -- and nothing drafts on it, a round being a
   --  rewind past what it proposed.
   --
   --  @param Item Architecture to ask about.
   --  @return True where the state is read in one place.
   --  Qwen4 is counted here as well, for now: its evaluator keeps one
   --  state a session and walks none of it back but to the front.
   function One_State_Slot (Item : Architecture) return Boolean
   is (Pure_SSM (Item) or else Is_RWKV (Item) or else Is_Jamba (Item)
       or else Item = Qwen4_Exp);

   --  Whether a layer of a hybrid architecture is a linear one. The
   --  full attention layers are every Linear_Every-th, counting from one,
   --  as the file counts them; an architecture with no interval has none.
   --  A block past the stack attends in full whatever its index would
   --  say: counted as linear, a hybrid's block was dealt no pages, and
   --  its table was the next layer's.
   --
   --  @param Settings The model's configuration.
   --  @param Layer Layer index, counting from nought.
   --  @return True where the layer keeps a state rather than a cache.
   function Linear (Settings : Configuration; Layer : Natural) return Boolean
   is (Layer < Settings.Layers
       and then
       (Pure_SSM (Settings.Kind)
       or else Is_RWKV (Settings.Kind)
       or else (Is_Jamba (Settings.Kind)
                and then Layer < Max_Block_Count
                and then Settings.Mamba_Layer (Layer))
       or else (Is_Lfm3 (Settings.Kind)
                and then Layer < Max_Block_Count
                and then Settings.Conv_Layer (Layer))
       or else (Settings.Linear_Every > 0
                and then (Layer + 1) mod Settings.Linear_Every /= 0)));

   --  Widths the linear layers' projections have: the queries and keys
   --  together, the values, and the three at once, which is what the
   --  convolution runs over.
   --
   --  @param Settings The model's configuration.
   --  @return Key heads times the state size.
   function Key_Width (Settings : Configuration) return Natural
   is (Settings.Key_Heads * Settings.State_Size);

   --  Return the configured value-head count times the recurrent state width.
   --  @param Settings The model's configuration.
   --  @return Value heads times the state size.
   function Value_Width (Settings : Configuration) return Natural
   is (Settings.Value_Heads * Settings.State_Size);

   --  Return the mixed key/value coordinate width used by the configured recurrent layers.
   --  @param Settings The model's configuration.
   --  @return Twice the key width and the value width.
   function Mix_Width (Settings : Configuration) return Natural
   is (2 * Key_Width (Settings) + Value_Width (Settings));

   --  The feed-forward width one activation buffer has to hold: an expert's
   --  when the model has experts, and the dense block's when it does not.
   --  Jamba is both at once -- a mixture on some layers, a dense block on
   --  others -- so its buffer holds the wider of the two, or a dense layer
   --  whose width is the larger overflows a buffer cut to the expert's.
   --
   --  @param Settings Configuration to inspect.
   --  @return Width in elements.
   function Feed_Width (Settings : Configuration) return Natural
   is (if Is_Jamba (Settings.Kind) or else Is_MLA (Settings.Kind) or else Settings.Kind = Gemma4
       then Natural'Max (Settings.Expert_Feed, Settings.Feed_Forward)
       elsif Settings.Experts > 0
       then Settings.Expert_Feed
       else Settings.Feed_Forward);

   --  A prepared, immutable model.
   type Model is tagged limited private;
   --  Replace the model's chat template with one the caller supplies.
   --
   --  For models whose own template this build will not compile, or whose
   --  caller wants another. The source is compiled and validated exactly as
   --  an embedded one is, so an unusable replacement is refused rather than
   --  stored.
   --
   --  @param Item Prepared model.
   --  @param Source Template source.
   --  @param Bounds Limits applied while compiling.
   --  @param Status Success, or why the source was refused.
   --  @param Name Explicit format name for Template_Format; empty recognizes the format from the source.
   procedure Use_Template
     (Item   : in out Model;
      Source : String;
      Bounds : Model_Runner.Limits.Model_Limits;
      Status : out Model_Runner.Errors.Error_Info;
      Name   : String := "");

   --  What to decode the weight matrices into before evaluating them.
   --
   --  No_Repack reads them as the file stores them, decoding a span on every
   --  pass. The other two decode every matrix once at load and evaluate from
   --  that copy, which costs four bytes a weight or two against about one.
   --
   --  To_F32 cannot change what the model says: the values written are the
   --  ones the decoder produces, in the order the kernels read them, and a
   --  test holds the logits to the bit.
   --
   --  To_BF16 can, and does. A brain float keeps eight mantissa bits where
   --  binary32 keeps twenty-three, so a value the decoder produced may not
   --  be representable and is rounded to the nearest one that is. It halves
   --  the copy. Whether that trade is worth taking is a measurement, and
   --  the README carries it.
   --
   --  To_Rows is not that kind of copy at all. It decodes nothing: the
   --  four-bit k-quant's weight matrices are written out again in the same
   --  bytes, eight rows interleaved, so that a lane of the product's
   --  accumulator is a row rather than an eighth of one. The copy is the
   --  same size as what it copies, nothing is rounded, and every other
   --  format in the file is left where it lies. What it is for is the
   --  kernel it lets a prompt take -- eight rows against eight vectors,
   --  where the row-major layout allows eight against four -- and
   --  Model_Runner.Quantization.Interleave describes the arrangement.
   --
   --  It is the one repacking mode that says nothing about the numbers and
   --  everything about their order, which is why it is a mode here rather
   --  than a thing done to every model that could take it: it costs a
   --  second copy of the weights, and a caller who cannot spare that should
   --  not have it forced on them.
   --
   --  @enum No_Repack Retain the model's original tensor storage.
   --  @enum To_F32 Decode eligible weights into binary32 storage at preparation.
   --  @enum To_BF16 Copy eligible weights into rounded bfloat16 storage at preparation.
   --  @enum To_Rows Interleave eligible packed rows without decoding or changing their numerical values.
   type Repack_Mode is (No_Repack, To_F32, To_BF16, To_Rows);

   --  How a session stores the keys and values it has committed.
   --
   --  Exact keeps them as the engine computes them, which is the correctness
   --  baseline every published figure is taken against. Halved stores each
   --  one as binary16: two bytes an element instead of four, at the cost of
   --  eleven mantissa bits, which for a long context is the difference
   --  between a session that fits and one that does not. It is lossy and it
   --  is measured; the README says by how much.
   --  Eighth stores each element as one signed byte with a scale for the
   --  row it belongs to: a quarter of the bytes. A row is one position's
   --  keys, or its values, for one layer -- which is the unit the evaluator
   --  already writes and reads whole, and the smallest unit that has a
   --  magnitude of its own to scale by.
   --  Fourth stores each element as four bits -- two an element to a byte
   --  -- with a scale for every thirty-two of them rather than for the
   --  row: sixteen levels are too few to spread over a row whose one
   --  outlying channel would set the step for the rest, and a block of
   --  thirty-two is the unit the other runtime's four-bit cache scales by,
   --  and rounds the way it rounds. Five bits an element with its scale,
   --  a sixth and a bit of the exact cache's bytes, and the coarsest thing
   --  this program does to a number it will read back.
   --  Float_Eighth stores each value directly as OCP E4M3FN.  It occupies
   --  the same byte an element as Eighth, but carries no row-dependent
   --  quantization: independently produced caches can name the format and
   --  every value has the same interpretation.  It is appended so snapshot
   --  precision codes written by earlier versions retain their meaning.
   --  Transformed_Fourth appends q4t keys: a
   --  fixed orthonormal transform followed by Fourth's byte/scale body.
   --  Its values remain ordinary Fourth when Same_As_Keys is requested.
   --  Appending it likewise leaves every older snapshot code unchanged.
   --
   --  @enum Exact Store committed cache coordinates in their computed binary32 representation.
   --  @enum Halved Store coordinates as IEEE binary16, with lossy rounding.
   --  @enum Eighth Store signed eight-bit coordinates with the row's scale.
   --  @enum Fourth Store four-bit coordinates with a scale for each group of thirty-two.
   --  @enum Float_Eighth Store each coordinate as OCP E4M3FN without a row-dependent scale.
   --  @enum Transformed_Fourth Apply the fixed orthonormal key transform before four-bit packing; default values use
   --    ordinary Fourth.
   type Cache_Precision is
     (Exact, Halved, Eighth, Fourth, Float_Eighth, Transformed_Fourth);

   --  How the values are stored where a caller asks for something other
   --  than the keys' storage: the keys', or one of the two packed storages.
   --  Attention reads the two sides differently, and the values bear the
   --  coarser one.
   --
   --  @enum Same_As_Keys Derive value storage from the key choice, using ordinary Fourth beside transformed keys.
   --  @enum Value_Eighth Override value storage with signed eight-bit row-scaled coordinates.
   --  @enum Value_Fourth Override value storage with scaled four-bit groups.
   type Value_Precision is (Same_As_Keys, Value_Eighth, Value_Fourth);

   --  What the values' storage is beside the keys'. Same_As_Keys is
   --  ordinary Fourth beside Transformed_Fourth: q4t is asymmetric by
   --  design and transforms keys only.
   --
   --  @param Cache The keys' storage.
   --  @param Values The values' choice.
   --  @return The precision the values are held in.
   function Values_Held
     (Cache : Cache_Precision; Values : Value_Precision) return Cache_Precision
   is (case Values is
         when Same_As_Keys =>
           (if Cache = Transformed_Fourth then Fourth else Cache),
         when Value_Eighth => Eighth,
         when Value_Fourth => Fourth);

   --  Whether a pairing of the keys' storage and the values' is one this
   --  stores: both alike, or both packed.
   --
   --  @param Cache The keys' storage.
   --  @param Values The values' choice.
   --  @return True where a session may be opened with the pair.
   function Stores_Pair
     (Cache : Cache_Precision; Values : Value_Precision) return Boolean
   is (Values = Same_As_Keys
       or else Cache in Eighth | Fourth | Float_Eighth | Transformed_Fourth);

   --  Whether a model's layer geometry can use this key-cache storage.
   --  Most storages accept every supported configuration. Q4T additionally
   --  requires each key head to contain whole transform groups.
   --
   --  @param Settings The model configuration to inspect.
   --  @param Cache Proposed key-cache storage.
   --  @return True when Plan/Open can represent the pairing.
   function Cache_Compatible
     (Settings : Configuration;
      Cache    : Cache_Precision) return Boolean;

   --  Whether a session keeps its values in its keys' rows: a latent read
   --  absorbed (Configuration.Latent_Attention), whose value is its key
   --  past the rotated slice, in a cache whose values are held as its
   --  keys are and neither packed.
   --
   --  @param Settings The model's configuration.
   --  @param Cache The keys' storage.
   --  @param Values The values' choice.
   --  @return True where the values are not stored apart.
   function Values_In_Keys
     (Settings : Configuration;
      Cache    : Cache_Precision;
      Values   : Value_Precision := Same_As_Keys) return Boolean
   is (Settings.Latent_Attention
       and then Values = Same_As_Keys
       and then Cache in Exact | Halved
       and then Settings.KV_Heads = 1
       and then Settings.Head_Size > Settings.Value_Size);

   --  The elements a position's values take in their own storage: none
   --  where they are the keys' rows.
   --
   --  @param Settings The model's configuration.
   --  @param Cache The keys' storage.
   --  @param Values The values' choice.
   --  @return Elements a position's values are stored in.
   function Stored_Values
     (Settings : Configuration;
      Cache    : Cache_Precision;
      Values   : Value_Precision := Same_As_Keys) return Natural
   is (if Values_In_Keys (Settings, Cache, Values) then 0
       else Value_Row_Width (Settings));

   --  Whether a paged device cache keeps a layer's values in its rows of
   --  keys, past the layer's keys: where its keys and values together are
   --  no wider than a row of keys -- Gemma 4's global layers, and E4B's
   --  windowed ones -- in an exact or halved cache whose rows of keys and
   --  of values are one width. Such a layer's page is half a page.
   --
   --  @param Settings The model's configuration.
   --  @param Layer The layer, whose cache is the one it reads.
   --  @param Held The cache's storage.
   --  @param Paged Whether the device's cache is paged.
   --  @return True where the values are packed.
   function Packs_Values
     (Settings : Configuration;
      Layer    : Natural;
      Held     : Cache_Precision;
      Paged    : Boolean) return Boolean;

   --  The identifier a caller names a cache precision by.
   --
   --  @param Item Precision to name.
   --  @return Lower-case identifier such as "f16".
   function Cache_Name (Item : Cache_Precision) return String
   is (case Item is
         when Exact  => "f32",
         when Halved => "f16",
         when Eighth => "q8",
         when Fourth => "q4",
         when Float_Eighth => "f8_e4m3",
         when Transformed_Fourth => "q4t");

   --  How a matrix product multiplies.
   --
   --  Float_Activations widens every weight to binary32 and accumulates in
   --  binary64, which is what every figure published before this mode
   --  existed was measured against and what the reference backend does.
   --  Integer_Activations rounds the vector to one byte an element, with a
   --  scale for every thirty-two of them, and multiplies two integers into
   --  an exact block sum -- more accurate than the other within a block,
   --  since nothing there rounds, and less accurate across the vector,
   --  since the input was rounded once before it arrived.
   --
   --  Only the formats and widths that line up take the second: a weight
   --  format without an integer kernel, or a width that is not a whole
   --  number of blocks, is computed the first way whatever is asked for.
   --
   --  Mixed_Activations is the second everywhere but the attention
   --  projections, which take the first. What that is for: the rounding's
   --  error is tolerable in either the attention or the feed-forward of a
   --  block and not, compounded, in both -- Gemma 2 answers three tool
   --  tasks of ten with everything rounded, seven with nothing, and eight
   --  with its attention left whole -- and the attention projections are
   --  a tenth of the weight, so nearly all of the speed stays. Chosen by
   --  the role a weight plays, which the model reads from its name.
   --
   --  @enum Float_Activations Use floating-point activations for every matrix role.
   --  @enum Integer_Activations Use supported integer activation kernels, falling back where a format or width is
   --    unsupported.
   --  @enum Mixed_Activations Retain floating-point attention projections while eligible other roles use integer
   --    activations.
   type Arithmetic_Mode is
     (Float_Activations, Integer_Activations, Mixed_Activations);

   --  The identifier a caller names an arithmetic by.
   --
   --  @param Item Arithmetic to name.
   --  @return Lower-case identifier: "f32", "int8" or "mixed".
   function Arithmetic_Name (Item : Arithmetic_Mode) return String
   is (case Item is
         when Float_Activations   => "f32",
         when Integer_Activations => "int8",
         when Mixed_Activations   => "mixed");

   --  Which roles of weight an arithmetic quantizes the activations of.
   --
   --  @param Item Arithmetic to ask about.
   --  @return The roles that round, for Backend.CPU to be told.
   function Quantized_Roles
     (Item : Arithmetic_Mode) return Model_Runner.Backend.CPU.Role_Set
   is (case Item is
         when Float_Activations   => Model_Runner.Backend.CPU.No_Role,
         when Integer_Activations => Model_Runner.Backend.CPU.Every_Role,
         when Mixed_Activations   =>
           [Model_Runner.Tensors.Role_Attention => False, others => True]);

   --  The word a caller types for a repacking mode.
   --
   --  @param Item Mode to name.
   --  @return Lower-case identifier such as "bf16".
   function Repack_Name (Item : Repack_Mode) return String
   is (case Item is
         when No_Repack => "none",
         when To_F32    => "f32",
         when To_BF16   => "bf16",
         when To_Rows   => "rows");

   --  Whether a processor run that named no layout takes the panels: the
   --  processor has their kernels, and a file of this many bytes leaves
   --  room for them -- the panels held beside the file's cached pages, and
   --  a margin -- and fits the one allocation they are. What `run` does
   --  unasked, and what `tests speed` does so its figures are run's.
   --
   --  @param Weights The model file's bytes.
   --  @param Max_Allocation The most one allocation may take.
   --  @param Available The host memory free now.
   --  @return True when the panels are the default.
   function Panels_Unasked
     (Weights        : Interfaces.Unsigned_64;
      Max_Allocation : Interfaces.Unsigned_64;
      Available      : Interfaces.Unsigned_64) return Boolean;
   --  What a caller asks of the rotation, over what the file states.
   --
   --  A model is trained at one context length and its rotation is written
   --  for that length. Stretching the rotation -- turning by a smaller angle
   --  a position, so that more positions fit in the same span of angles --
   --  is what lets it be run past that length, and it is a decision the
   --  person running the model gets to make: a file written by an author
   --  who did not stretch it can still be stretched by whoever runs it.
   --
   --  Everything the stretch needs is read from the file already. This is
   --  the same set of numbers, asked for rather than read, and each is
   --  applied only where the caller named it -- so asking for a factor and
   --  nothing else takes the file's own band and attenuation with it.
   --
   --  Unasked means the file decides, which is what every caller before
   --  this meant and what the default is.
   --
   --  @enum Unasked Use the rotation policy stated by the model file.
   --  @enum As_Trained Request the trained rotation without a caller-selected stretch.
   --  @enum Linear_Stretch Request linear scaling of position angles by the configured stretch factor.
   --  @enum Yarn_Stretch Request YaRN stretching using the supplied ramp, original context and attenuation overrides.
   type Rotary_Request_Kind is
     (Unasked, As_Trained, Linear_Stretch, Yarn_Stretch);

   --  Caller rotation overrides; zero-valued optional parameters leave the model's corresponding choice intact.
   --  @field Kind Which stretch, or Unasked to leave the file to decide.
   --  @field Factor What the rotation is stretched by, as a person states
   --    it: two is twice the context. Zero is unasked.
   --  @field Base The angle the first pair turns by, which every other pair
   --    is derived from. Zero is unasked.
   --  @field Original The context the model was trained on, which Yarn
   --    derives its ramp from. Zero is unasked.
   --  @field Beta_Fast The fast end of the band Yarn mixes across. Zero is
   --    unasked.
   --  @field Beta_Slow The slow end of it. Zero is unasked.
   --  @field Attenuation What Yarn attenuates the whole rotation by. Zero
   --    is unasked.
   type Rotary_Request is record
      Kind : Rotary_Request_Kind := Unasked;

      --  What the rotation is stretched by, as a person states it: two is
      --  twice the context. Zero is unasked. The kernels hold its
      --  reciprocal, which is what the file states and what the arithmetic
      --  wants, and the conversion is done once here rather than in every
      --  caller.
      Factor : Model_Runner.Numerics.Wide_Real := 0.0;

      --  The angle the first pair turns by, which every other pair is
      --  derived from. Zero is unasked.
      Base : Model_Runner.Numerics.Wide_Real := 0.0;

      --  What Yarn derives its ramp from: the context the model was
      --  trained on, the band it interpolates across, and the attenuation
      --  it puts on the whole. Zero is unasked for each of them.
      Original    : Natural := 0;
      Beta_Fast   : Model_Runner.Numerics.Wide_Real := 0.0;
      Beta_Slow   : Model_Runner.Numerics.Wide_Real := 0.0;
      Attenuation : Model_Runner.Numerics.Wide_Real := 0.0;
   end record;

   --  Nothing asked, which is what a caller who names none of these means.
   No_Rotary_Request : constant Rotary_Request := (others => <>);

   --  Write a draft model's output head again at four bits a weight.
   --
   --  A draft's head is the widest product of its token -- half of Gemma
   --  3 270M's, a vocabulary of 262,144 against a width of 640 -- and what
   --  the head says is only ever a proposal: the model it drafts for
   --  checks every token, so a coarser head changes how many are taken
   --  and never what the run writes. Re-encoded as the legacy four-bit
   --  kind, block by block from the decoded rows, into a copy the model
   --  owns; the embedding a tied head shares is left as it is. A head
   --  already at four bits or fewer, or one whose width is not whole
   --  blocks, is left alone.
   --
   --  @param Item Prepared model, used only to draft.
   --  @param Threads Workers to encode with.
   --  @param Status Success, or why the copy could not be made; the head
   --    is then the file's own, as before.
   procedure Lighten_Head
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Everything a model that only drafts is lightened by: its head at
   --  four bits (Lighten_Head) and its eight-bit layers at five
   --  (Lighten_Layers). One call, which the run command and the tool that
   --  measures it both make, so the two never draft with different
   --  copies.
   --
   --  @param Item Prepared model, used only to draft.
   --  @param Threads Workers to encode with.
   --  @param Status Success, or the first reason a copy could not be
   --    made; what could not be lightened is the file's own.
   procedure Lighten_Draft
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Write a draft model's eight-bit layer matrices again at five bits.
   --
   --  A draft's token is a read of its matrices, and what it proposes the
   --  model it drafts for checks token by token: five bits change how many
   --  proposals are kept and never what the run writes. Steelman-14B's
   --  trained 0.5B draft read so (as llama-quantize writes Q5_0 from its
   --  Q8_0 file): 20.97 tokens a second against 20.29, 83.3 per cent of
   --  proposals kept against 83.6; at four bits it kept 81.7. Matrices of
   --  any other format are left as they are.
   --
   --  @param Item Prepared model, used only to draft.
   --  @param Threads Workers to encode with.
   --  @param Status Success, or why a copy could not be made; that matrix
   --    is then the file's own.
   procedure Lighten_Layers
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Write the rows of the output head a draft from the block past the
   --  stack reads again at four bits, for that draft alone.
   --
   --  The block's proposals are scored against the head's first rows, and
   --  what it proposes the model checks token by token: a coarser copy of
   --  those rows changes how many proposals are kept and never what the
   --  run writes. The model's own head is untouched. Nothing is written
   --  for a head already at four bits or fewer, or not whole blocks wide.
   --
   --  @param Item Prepared model that drafts from its own block.
   --  @param Threads Workers to encode with.
   --  @param Status Success, or why the copy could not be made; drafts
   --    then read the head's own rows, as before.
   procedure Lighten_Draft_Head
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Write the block past the stack's eight-bit matrices again at four
   --  bits, for the drafts it makes.
   --
   --  Its proposals are checked token by token, so coarser weights change
   --  how many are kept and never what the run writes. For the device:
   --  Underdog-Saluki-27B drafting three a round on it 11.8 -> 12.7 tokens
   --  a second, the same proposals kept; on the processor, whose products
   --  round the activations as well, it kept 41 in a hundred against 59
   --  and lost. Nothing is written for a matrix at another format.
   --
   --  @param Item Prepared model that drafts from its own block.
   --  @param Threads Workers to encode with.
   --  @param Status Success, or why a copy could not be made; that matrix
   --    is then read as the file has it.
   procedure Lighten_Next_Block
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Bring into memory, a page at a time, what the processor will read of
   --  a model a device runs the rest of: a split dense model's feed-forward
   --  the host holds, in its panels and as the file has it for streaming,
   --  and a mixture's experts where they are not stacks on the device.
   --  A token reads only some of these, and a cold file is read from the
   --  disk at the first prompt that asks; read here in the background
   --  while a conversation's first line is typed, they are read before.
   --  Nothing is written; Stop is asked between matrices.
   --
   --  @param Item Prepared model.
   --  @param Stop Asked to stop, or null.
   procedure Warm_Host_Pages
     (Item : Model;
      Stop : Model_Runner.Cancellation.Token_Reference := null);

   --  The format the output head is read in, which Lighten_Head changes.
   --
   --  @param Item Prepared model.
   --  @return The head's tensor type.
   function Head_Format
     (Item : Model) return Model_Runner.GGUF.Tensor_Type;

   --  Load, validate and prepare a model from an open byte source.
   --
   --  The source must stay open for the life of the model.
   --
   --  @param Item Model to prepare; released first.
   --  @param Source Container already parsed from Bytes.
   --  @param Bytes Byte source the container was parsed from.
   --  @param Bounds Limits applied to the configuration and to allocation.
   --  @param Cancel Cancellation token, or null.
   --  @param Observer Progress observer, or null.
   --  @param Backend Backend the model will be evaluated on. Every tensor is
   --    checked against what that backend can read, so a model carrying a
   --    format it cannot take is refused here with
   --    Backend_Unsupported_Format naming the tensor and the format.
   --  @param Repack What to decode the weight matrices into, or No_Repack
   --    to read them as the file stores them.
   --  @param Fit_Required Whether a model whose matrices are larger than the
   --    backend's memory is refused. True refuses it, with both numbers in
   --    the message: such a model runs, by giving back the matrix wanted
   --    longest ago and uploading it again when it is next needed, but it
   --    runs slower than the processor would. False says the caller knows
   --    that -- because the caller set the budget -- and wants it anyway.
   --  @param Threads How many tasks may decode at once when repacking. The
   --    matrices are independent and each writes its own region, so this is
   --    the one part of a load that divides; at one it is what it was, which
   --    took thirteen seconds for a gigabyte while seven cores watched.
   --  @param Status Success, or the first diagnostic that stopped preparation.
   --  @param Stretch What the caller asks of the rotation, over what the
   --    file states. A model stretched by request may then be opened at a
   --    context longer than the one it was trained on; a model that was not
   --    may not, which is the rule as it was.
   --  @param Panel_Cache Where the weights written in panels are kept
   --    between processes, or empty for nowhere: with --repack rows, a
   --    file there whose panels still match the model's is mapped and read
   --    where it lies rather than written again, and a model whose panels
   --    were written afresh writes them there for the next load.
   --  @param Context Positions the session will hold, as the run named
   --    them, or nought where it named none: on the device, a dense
   --    model's room for its matrices is the device's heaps less that
   --    context -- or a planned one where none was named, which the
   --    session is then held to -- and less its states.
   --  @param Cache The precision the session will keep its context in,
   --    which is what that context is counted at.
   --  @param Paged Whether the session's cache on the device will be paged,
   --    which with the precision is what the device holds for it.
   --  @param Beside Bytes of the device a model prepared after this one --
   --    a draft -- will take: a dense model's room on the device is that
   --    much less, so that the two fit together.
   --  @param Expert_Cache Bytes explicitly reserved from a split mixture's
   --    matrix room for individually retained experts. Zero, the default,
   --    preserves the existing whole-layer placement.
   --  @param Target Prepared target whose embedding and output views a
   --    DSpark model borrows. It and its byte source must outlive the
   --    drafter; Close refuses to release a target while it is borrowed.
   procedure Prepare
     (Item     : in out Model;
      Source   : Model_Runner.GGUF.Containers.Container;
      Bytes    : in out Model_Runner.Byte_Sources.Source'Class;
      Bounds   : Model_Runner.Limits.Model_Limits :=
        Model_Runner.Limits.Default_Model_Limits;
      Cancel   : Model_Runner.Cancellation.Token_Reference := null;
      Observer : Model_Runner.Progress.Observer_Reference := null;
      Backend  : Model_Runner.Backend.Backend_Kind :=
        Model_Runner.Backend.Backend_CPU;
      Repack   : Repack_Mode := No_Repack;
      Fit_Required : Boolean := True;
      Threads  : Positive := 1;
      Status   : out Model_Runner.Errors.Error_Info;
      Stretch  : Rotary_Request := No_Rotary_Request;
      Panel_Cache : String := "";
      Context  : Natural := 0;
      Cache    : Cache_Precision := Exact;
      Paged    : Boolean := True;
      Beside   : Interfaces.Unsigned_64 := 0;
      Expert_Cache : Interfaces.Unsigned_64 := 0;
      Target : access Model'Class := null);

   --  What a device's room is for a dense model's matrices, as Prepare
   --  counts it: the device's heaps -- or the host's budget for them,
   --  where less -- less the session's context as the device will hold it
   --  at that many positions and precision, paged or a block, less the
   --  hybrid's states a drafted round's rewind keeps, and less
   --  Session_Margin. One function, so that the run choosing the device
   --  unasked weighs the room the load will give it: weighed against the
   --  budget instead, a sixteen-bit 7B of 14 GB went to the device and was
   --  refused there, where the processor had room.
   --
   --  @param Settings The model's configuration.
   --  @param Context Positions the session will hold.
   --  @param Cache The precision it keeps them in.
   --  @param Paged Whether the device's cache is paged.
   --  @return The room, or nought where the context leaves none.
   function Device_Room
     (Settings : Configuration;
      Context  : Natural;
      Cache    : Cache_Precision := Exact;
      Paged    : Boolean := True) return Interfaces.Unsigned_64;

   --  What Device_Room keeps back of the heaps for a session: its context
   --  as the device holds it, a hybrid's kept states and Session_Margin --
   --  so that a budget other than the device's own, one a run named, can be
   --  weighed the same way. Nought where the context cannot be planned.
   --
   --  @param Settings The model's configuration.
   --  @param Context Positions the session will hold.
   --  @param Cache The precision it keeps them in.
   --  @param Paged Whether the device's cache is paged.
   --  @return The bytes kept back.
   function Device_Kept_Back
     (Settings : Configuration;
      Context  : Natural;
      Cache    : Cache_Precision := Exact;
      Paged    : Boolean := True) return Interfaces.Unsigned_64;

   --  The positions Prepare plans a dense model's device room for when
   --  the run names none: the model's own context halves down to this
   --  while its matrices do not fit, and no further.
   Planned_Device_Context : constant := 16_384;

   --  What a device's room keeps back beside the context: the batch's
   --  buffers, the driver and the desktop. The heaps say half a gigabyte
   --  more than the part maps, and a paged context a sixth more than its
   --  plan, so a gigabyte left 16,384 positions too close.
   Device_Session_Margin : constant := 3 * 2 ** 29;

   --  What a split dense model's room gives up besides: the streamed
   --  feed-forward's answers and matrices a long prompt's batch holds.
   Split_Margin : constant := 2 ** 29;

   --  Tightenable bounds for CPU runtime attachments; callers cannot raise these initial hard caps.
   --
   --  @field Max_Adapters Maximum attached runtime adapters admitted within the fixed initial hard cap.
   --  @field Max_Pairs Maximum low-rank tensor pairs admitted across runtime attachments.
   --  @field Max_Rank Largest admitted low-rank adapter dimension.
   --  @field Max_Bytes Maximum owned bytes admitted for runtime adapter storage.
   type Adapter_Limits is record
      Max_Adapters : Positive := 8;
      Max_Pairs    : Positive := 4_096;
      Max_Rank     : Positive := 64;
      Max_Bytes    : Interfaces.Unsigned_64 := 1_073_741_824;
   end record;

   --  Initial adapter-admission caps; callers may supply tighter limits.
   Default_Adapter_Limits : constant Adapter_Limits := (others => <>);

   --  Keep owned F32 low-rank matrices beside the existing base layout, without expanding base weights.
   --  CPU/reference dense Llama, Qwen2, Qwen3, Qwen35 and Granite models are accepted. Device, mixture, lightened
   --  layers and mixing runtime attachments with F32 merging are refused. Optional next-layer storage
   --  is allowed, but attached sessions cannot execute its draft operation.
   --  The entire file is validated before publication; failure leaves weights, identity and accounting unchanged.
   --  @param Item Prepared model, with no open sessions.
   --  @param Source Parsed adapter container; every tensor must belong to a supported pair.
   --  @param Bytes Adapter payload source, which can close when this operation returns.
   --  @param Scale Finite positional scale, including zero and negative values.
   --  @param Status Success, lifecycle, compatibility, shape, scalar, source, limit or allocation refusal.
   --  @param Bounds Limits on total attached files, pairs, rank and owned storage.
   --  @param Cancel Optional cancellation observed between bounded reads and before publication.
   procedure Attach_Adapter
     (Item : in out Model; Source : Model_Runner.GGUF.Containers.Container;
      Bytes : in out Model_Runner.Byte_Sources.Source'Class;
      Scale : Real := 1.0; Status : out Model_Runner.Errors.Error_Info;
      Bounds : Adapter_Limits := Default_Adapter_Limits;
      Cancel : Model_Runner.Cancellation.Token_Reference := null);

   --  Return the owned bytes currently retained by runtime adapter attachments.
   --  @param Item Model to inspect.
   --  @return Owned runtime adapter matrices and descriptors in bytes, excluding per-session scratch.
   function Runtime_Adapter_Bytes (Item : Model) return Interfaces.Unsigned_64;

   --  Return the number of runtime adapters currently attached to the model.
   --  @param Item Model to inspect.
   --  @return Number of committed runtime adapter files; zero for ordinary or F32-merged models.
   function Runtime_Adapter_Count (Item : Model) return Natural;

   --  Merge a low-rank adapter into a prepared model's weights.
   --
   --  An adapter says what a fine-tune changed, as two small matrices per
   --  weight it touches: the product of the pair is the difference, and
   --  adding it makes the model the fine-tune produced. It is a merge and
   --  not a second set of weights carried alongside, so evaluation costs
   --  what it cost before and the adapter's own storage is released with the
   --  file it came from.
   --
   --  The model has to have been prepared with To_F32. A quantized weight is
   --  a block of packed bits with a scale, and adding an arbitrary
   --  difference to one means requantizing it, which is a different and
   --  lossier operation than this; refusing is honest where re-rounding
   --  every weight would be silent. To_BF16 is refused for the same reason,
   --  with eight mantissa bits rather than a block scale as the cause.
   --
   --  Refused while a session is open: what a session has already committed
   --  to its cache came from the weights as they were.
   --  All recognized pairs and their binary32 results are checked before any weight is written;
   --  a malformed later pair leaves the model unchanged. Non-finite scales, values and results
   --  are refused, as is malformed present alpha. Saved-context identity includes the full adapter
   --  payload, tensor descriptors and scaling. This adds validation/hash work at merge time.
   --
   --  @param Item Prepared model, which the merge modifies.
   --  @param Source Parsed adapter container.
   --  @param Bytes Byte source the adapter's tensors live in.
   --  @param Scale What to multiply the difference by, over and above the
   --    adapter's own alpha and rank. One is the adapter as trained.
   --  @param Status Success, Lifecycle_Model_Not_Ready,
   --    Lifecycle_Session_Active, Arch_Unsupported_Feature when the model was
   --    not prepared as binary32, Arch_Missing_Tensor when a pair is
   --    incomplete, Arch_Invalid_Tensor_Shape, Tensor_Non_Finite_Value or a metadata type/range error.
   procedure Merge_Adapter
     (Item   : in out Model;
      Source : Model_Runner.GGUF.Containers.Container;
      Bytes  : in out Model_Runner.Byte_Sources.Source'Class;
      Scale  : Real := 1.0;
      Status : out Model_Runner.Errors.Error_Info);

   --  What the backend this model was prepared for can do.
   --
   --  A caller building a request asks this rather than assuming: a backend
   --  that cannot batch is given one token at a time, which is a decision
   --  about what to ask for and not a failure. Two paths build requests, and
   --  when the clamp lived in one of them the other refused its first turn.
   --
   --  @param Item Prepared model.
   --  @return The capability record, all defaults before preparation.
   function Capability
     (Item : Model) return Model_Runner.Backend.Capabilities;

   --  What a prepared model holds, by category.
   --
   --  @param Item Prepared model.
   --  @return The account, all zero before preparation.
   function Accounting
     (Item : Model) return Model_Runner.Memory.Account;

   --  Release a model. Idempotent.
   --
   --  @param Item Model to release.
   --  @param Status Success, or Lifecycle_Session_Active when a session is
   --    still open on the model.
   procedure Close
     (Item   : in out Model;
      Status : out Model_Runner.Errors.Error_Info);

   --  Report whether a model is ready to evaluate.
   --
   --  @param Item Model to inspect.
   --  @return True only after every preparation stage succeeded.
   function Is_Ready (Item : Model) return Boolean;

   --  Validated configuration of a prepared model.
   --
   --  @param Item Prepared model.
   --  @return Configuration; all zeros when the model is not ready.
   function Config (Item : Model) return Configuration;

   --  The model's tokenizer.
   --
   --  @param Item Prepared model.
   --  @return Read-only reference to the loaded vocabulary.
   function Vocabulary
     (Item : Model) return access constant Model_Runner.Tokenizer.Vocabulary;

   --  Read and validate the architecture configuration without loading any
   --  tensor data.
   --
   --  Used by the inspect command, which reports what a model declares without
   --  paying for the weights.
   --
   --  @param Source Validated container.
   --  @param Bounds Limits applied to the configuration.
   --  @param Settings Validated configuration; all zeros on failure.
   --  @param Status Success or an architecture diagnostic.
   procedure Read_Config
     (Source   : Model_Runner.GGUF.Containers.Container;
      Bounds   : Model_Runner.Limits.Model_Limits :=
        Model_Runner.Limits.Default_Model_Limits;
      Settings : out Configuration;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Report whether the model file carries a chat template.
   --
   --  @param Item Prepared model.
   --  @return True when tokenizer.chat_template is present.
   function Has_Template (Item : Model) return Boolean;

   --  Report whether the chat template compiled into the supported subset.
   --
   --  A model whose template is present but unsupported is still usable in raw
   --  mode; conversation mode reports Template_Condition instead of guessing.
   --
   --  @param Item Prepared model.
   --  @return True when the template is compiled and renderable.
   function Template_Ready (Item : Model) return Boolean;

   --  Why the chat template is unusable, when it is.
   --
   --  @param Item Prepared model.
   --  @return Success when the template compiled or is absent.
   function Template_Condition
     (Item : Model) return Model_Runner.Errors.Error_Info;

   --  The tool-call format recognized in the model's chat template, or named by its caller.
   --
   --  Use_Template honors an explicit name, otherwise recognizing the source as Prepare does for an
   --  embedded template. Recognition alone does not replace the compiled source. Template_Stood_In
   --  separately reports when a carried format replaced an embedded template. A caller reads tool
   --  calls using Templates.Syntax_Of.
   --
   --  @param Item Prepared model.
   --  @return Recognized or explicit format name, or empty when the source has no recognized format.
   function Template_Format (Item : Model) return String;

   --  Whether a carried format was chosen for the model rather than named.
   --
   --  True when Prepare recognised the model's own template, which would
   --  not compile, as a carried format and compiled that instead. A caller
   --  who wants to say so to a reader asks here; one who names a format
   --  through Use_Template afterwards resets it.
   --
   --  @param Item Prepared model.
   --  @return True when a carried format replaced the embedded template.
   function Template_Stood_In (Item : Model) return Boolean;

   --  The sampling settings the file says it is run with (general.sampling.*),
   --  each read and in range; this program's own for the rest.
   --
   --  @param Item A prepared model.
   --  @return The settings.
   function File_Sampling (Item : Model) return Model_Runner.Sampling.Configuration;

   --  Which of File_Sampling's settings the file says: none for a file
   --  that says none.
   --
   --  @param Item A prepared model.
   --  @return The set of them.
   function File_Sampling_Keys (Item : Model) return Model_Runner.Sampling.Key_Set;

   --  The compiled chat template.
   --
   --  @param Item Prepared model.
   --  @return Read-only reference; not renderable unless Template_Ready.
   function Template
     (Item : Model) return access constant Model_Runner.Templates.Compiled;

   --  Memory accounted during preparation.
   --
   --  @param Item Prepared model.
   --  @return Allocation account.
   function Account (Item : Model) return Model_Runner.Memory.Account;

   ---------------------------------------------------------------------------
   --  Sessions
   ---------------------------------------------------------------------------

   --  States a session moves through. Every operation checks the state and
   --  reports Lifecycle_Invalid_State rather than acting on a session that
   --  cannot serve the request.
   --  Where a session is.
   --
   --  A phase of the session, not of a request. Completed and Cancelled were
   --  declared here and reachable by nothing, and they could not have been
   --  reached correctly: a request that finishes or is cancelled leaves the
   --  session ready for the next one, and what became of the request is in
   --  the result it produced. A session that has failed is a different
   --  matter, because nothing further can be asked of it.
   --
   --  @enum Ready The session can accept a new request at its committed position.
   --  @enum Evaluating_Prompt Prompt evaluation currently owns the session.
   --  @enum Generating Token generation currently owns the session.
   --  @enum Failed An unrecoverable operation failure prevents further session requests.
   --  @enum Closed Session-owned buffers and cache storage have been released.
   type Session_State is
     (Ready,
      Evaluating_Prompt,
      Generating,
      Failed,
      Closed);

   --  The parts of an evaluation a budget attributes time to.
   --
   --  Coarse on purpose: these are the boundaries a caller can act on, and a
   --  finer division would measure the clock as much as the work. Attending
   --  is the one that grows with the context while the rest are linear in
   --  it, which is the whole reason a prompt's budget is not a token's --
   --  the token budget under `tests benchmark` models the linear parts and
   --  says in its own output that attention is not among them.
   --
   --  Fusing is the one that is not a part of a layer but the whole of one.
   --  Where a layer goes over to a device as a single sequence, nothing
   --  between the normalization at its front and the join at its back comes
   --  back to the host, so the host has one clock reading for the lot and
   --  no way to divide it. It used to be charged to Attending, which made
   --  the budget report attending as the largest cost on the device when an
   --  ablation of attention.comp says attention is a thirtieth of that.
   --  A phase that cannot be measured is named rather than guessed at.
   --
   --  @enum Normalizing Time spent normalizing or otherwise preparing layer coordinates.
   --  @enum Projecting Time spent producing attention or other projection coordinates.
   --  @enum Rotating Time spent applying positional rotations.
   --  @enum Attending Time spent forming and applying attention probabilities.
   --  @enum Feeding Time spent evaluating feed-forward blocks.
   --  @enum Joining Time spent joining sublayer results and residual coordinates.
   --  @enum Fusing Whole device-layer time that cannot be split into host-visible subphases.
   --  @enum Reading_Out Time spent forming the final output distribution.
   type Phase is
     (Normalizing, Projecting, Rotating, Attending, Feeding, Joining,
      Fusing, Reading_Out);

   --  How long each of them took, in one run.
   type Phase_Times is array (Phase) of Duration;

   --  Mutable evaluation state: the KV cache, the activation buffers and the
   --  committed position.
   type Session is tagged limited private;

   --  What the routing-aware expert-cache policy has observed in this
   --  session. A promotion means that an expert entered the candidate hot
   --  set; moving its weights remains the backend's separate decision.
   --
   --  @field Observations Routing observations supplied to the session's expert-cache policy.
   --  @field Hits Observed routes whose expert is already retained in the candidate hot set.
   --  @field Misses Observed routes whose expert is absent from the candidate hot set.
   --  @field Promotions Experts newly promoted to the candidate hot set; weight movement is separate.
   --  @field Evictions Experts removed from the candidate hot set.
   --  @field Admissions Expert-weight admissions retained by the session's backend policy.
   --  @field Device_Runs Expert products actually executed on the device.
   --  @field Work_Plan_Hits Repeated route assignments reusing retained scheduling descriptors.
   --  @field Work_Plan_Misses Route assignments requiring new scheduling descriptors.
   --  @field Resident_Bytes Current resident expert-weight storage in bytes.
   --  @field Reserve_Bytes Expert-cache storage reserved separately from current resident weights.
   type Expert_Cache_Statistics is record
      Observations : Interfaces.Unsigned_64 := 0;
      Hits         : Interfaces.Unsigned_64 := 0;
      Misses       : Interfaces.Unsigned_64 := 0;
      Promotions   : Interfaces.Unsigned_64 := 0;
      Evictions    : Interfaces.Unsigned_64 := 0;
      Admissions   : Interfaces.Unsigned_64 := 0;
      Device_Runs  : Interfaces.Unsigned_64 := 0;
      --  Exact repeated routing assignments whose scheduling descriptors were reused.
      --  Multi-token, fully resident mixtures reduced in route order on the device.
      Batched_Device_Aggregations : Interfaces.Unsigned_64 := 0;
      --  Host coefficient metadata remains bounded separately from device weights.
      Metadata_Bytes, Largest_Metadata_Layer : Interfaces.Unsigned_64 := 0;
      --  Tokens actually reconstructed by Inkling rewind, excluding retained KV rows.
      Replayed_Tokens : Interfaces.Unsigned_64 := 0;
      Work_Plan_Hits : Interfaces.Unsigned_64 := 0;
      Work_Plan_Misses : Interfaces.Unsigned_64 := 0;
      Resident_Bytes : Interfaces.Unsigned_64 := 0;
      Reserve_Bytes  : Interfaces.Unsigned_64 := 0;
   end record;

   --  Read the routing-aware expert cache's current counters.
   --
   --  @param Item Session to inspect.
   --  @return Current expert-cache statistics.
   function Expert_Cache_Stats (Item : Session) return Expert_Cache_Statistics;

   --  A session named rather than passed.
   type Session_Access is access all Session;

   --  Ask a session to keep account of where its time goes, or to stop.
   --
   --  Off by default, and worth saying why it is a switch rather than
   --  always on: the clock is read at every boundary below, which is about a
   --  hundred and fifty reads for a batch of a hundred and ten and nothing
   --  beside the second that batch takes -- but a run nobody asked a budget
   --  of should not pay even that, and a timing that is always collected is
   --  a timing that eventually gets read by something that should not.
   --
   --  Turning it on clears what was there, so a caller measures the run it
   --  asked about rather than that run plus whatever came before.
   --
   --  @param Item Session to account for.
   --  @param Wanted True to keep account, False to stop.
   procedure Account (Item : in out Session; Wanted : Boolean);

   --  What each phase of this session's evaluations has taken.
   --
   --  Zero everywhere when nothing was accounted for, which is what a caller
   --  that never asked sees. The sum is less than a run's wall time and is
   --  meant to be: what is outside these phases is the caller's own work,
   --  the pool's rendezvous, and whatever the operating system did instead.
   --
   --  @param Item Session to read.
   --  @return The times, one per phase.
   function Time_Spent (Item : Session) return Phase_Times;

   --  The fewest positions a batch holds for a split mixture's expert stacks
   --  to be streamed to the device rather than run on the processor's pool.
   --
   --  A mixture too big for the device keeps its experts on the processor,
   --  and a generated token's handful of experts is the pool's to run. A
   --  long batch touches nearly every expert of every layer, and the device
   --  runs them far faster than the pool does, so for a batch this long the
   --  stacks are copied over a layer at a time -- the next layer's in the
   --  background while this one runs -- and the whole layer goes to the
   --  device. qwen3.6-35b-a3b's prompt of 434 read 123 tokens a second
   --  split and 207 streamed, and one of 1302, 107 and 168.
   Stream_Least_Default : constant := 256;

   --  And the fewest a split dense model's batch holds for the feed-forward
   --  its processor keeps to be streamed to the device instead, never more
   --  than Stream_Least. Measured first on prompts read alone (ThinkingCap's
   --  110 in 1.71 s on the processor's half and 1.49 streamed), it was 48;
   --  in a conversation, where the file's rows the upload reads compete
   --  with everything else for memory, warm turns of 65 to 135 new tokens
   --  took 3.3 to 5.1 s on the processor and 4.0 to 9.7 s streamed, with
   --  one of 40.6 s that read the rows from the disk again. So a dense
   --  model streams from the same length a mixture does.
   Feed_Stream_Least : constant := 256;

   --  Change it, for the run: a test streams a fixture's short batch.
   --
   --  @param Positions The fewest positions a streamed batch holds.
   procedure Set_Stream_Least (Positions : Positive);

   --  How deep into its context a split mixture's token or round runs on
   --  the processor whole: the processor's attention grows with the
   --  positions behind a token, the device's far slower. Qwen3-30B-A3B
   --  Q4_K_M generated 19.0 tokens a second on the processor and 17.4 split
   --  about 550 positions in, 16.9 and 16.7 at 1,617, 12.0 and 14.7 at
   --  4,679, 7.2 and 13.3 at 8,315.
   Host_Depth_Most_Default : constant := 1_536;

   --  Change it, for the run: a test crosses it inside a fixture's prompt.
   --
   --  @param Positions The most positions a call on the processor reaches.
   procedure Set_Host_Depth_Most (Positions : Natural);

   --  The session's worker pool, as something that can be handed to a
   --  package that must not know what a pool is.
   --
   --  Sampling is the caller this exists for. It walks the vocabulary twice
   --  a token -- once for logits that are not numbers and once for the
   --  highest -- and both walks ran on the task that had just finished
   --  waiting for five, which the budget in the README puts at a quarter of
   --  a millisecond of a fifteen-millisecond token. It may not depend on a
   --  backend, so it takes a Model_Runner.Shares.Team instead and this is
   --  where the engine's own pool becomes one.
   --
   --  Null where the session runs on no pool, which is what a null team
   --  means everywhere: the caller does the work itself.
   --
   --  @param Item Session to read.
   --  @return A team, or null.
   function Sharing (Item : Session) return Model_Runner.Shares.Team_Access;

   --  Estimate the memory a session with the requested capacity would need.
   --
   --  Called before any session allocation, so an impossible request is
   --  rejected without touching the allocator.
   --
   --  @param Item Prepared model.
   --  @param Context Requested context capacity in tokens.
   --  @param Plan Estimate; Valid is False on overflow.
   --  @param Status Success or Memory_Plan_Overflow.
   --  @param Cache Precision the session would store its context in, which
   --    is half the bytes for Halved and the whole reason to ask.
   --  @param Values Where the values are stored otherwise than the keys.
   procedure Plan_Session
     (Item    : Model;
      Context : Natural;
      Plan    : out Model_Runner.Memory.Session_Plan;
      Status  : out Model_Runner.Errors.Error_Info;
      Cache   : Cache_Precision := Exact;
      Values  : Value_Precision := Same_As_Keys);

   --  Plan a session with an explicit attention tile; the original profile retains eight rows.
   --  @param Item Prepared model.
   --  @param Context Requested context capacity.
   --  @param Plan Estimate, invalid when refused.
   --  @param Status Success or the reason the request was refused.
   --  @param Cache Key-cache precision.
   --  @param Values Value-cache precision.
   --  @param Query_Rows Attention tile, either eight or sixteen rows.
   procedure Plan_Session
     (Item    : Model;
      Context : Natural;
      Plan    : out Model_Runner.Memory.Session_Plan;
      Status  : out Model_Runner.Errors.Error_Info;
      Cache   : Cache_Precision := Exact;
      Values  : Value_Precision := Same_As_Keys;
      Query_Rows : Positive);

   --  Estimate session memory from a configuration alone.
   --
   --  @param Settings Validated configuration.
   --  @param Context Requested context capacity; 0 uses the model's own.
   --  @param Plan Estimate; Valid is False on overflow.
   --  @param Status Success or Memory_Plan_Overflow.
   --  @param Cache Precision the session would store its context in.
   --  @param Values Where the values are stored otherwise than the keys.
   procedure Plan_For
     (Settings : Configuration;
      Context  : Natural;
      Plan     : out Model_Runner.Memory.Session_Plan;
      Status   : out Model_Runner.Errors.Error_Info;
      Cache    : Cache_Precision := Exact;
      Values   : Value_Precision := Same_As_Keys);

   --  Plan from configuration with an explicit attention tile.
   --  @param Settings Validated model configuration.
   --  @param Context Requested context capacity; zero uses the model's own.
   --  @param Plan Estimate, invalid when refused.
   --  @param Status Success or the reason the request was refused.
   --  @param Cache Key-cache precision.
   --  @param Values Value-cache precision.
   --  @param Query_Rows Attention tile, either eight or sixteen rows.
   procedure Plan_For
     (Settings : Configuration;
      Context  : Natural;
      Plan     : out Model_Runner.Memory.Session_Plan;
      Status   : out Model_Runner.Errors.Error_Info;
      Cache    : Cache_Precision := Exact;
      Values   : Value_Precision := Same_As_Keys;
      Query_Rows : Positive);

   --  Open a session on a prepared model.
   --
   --  Several sessions may be open on one model at once; see the note at
   --  the top of this specification for what they do and do not share.
   --
   --  @param Item Session to open; closed first.
   --  @param Source Prepared model; must outlive the session.
   --  @param Context Context capacity in tokens; 0 uses the model's own.
   --  @param Session_Bounds Limits applied to the request.
   --  @param Workers Worker pool used for matrix-vector products, or null to
   --    compute them on the calling task. The pool must outlive the session.
   --    Results do not depend on the worker count.
   --  @param Cache How the session stores what it commits. Exact is the
   --    precision the engine computes in and the correctness baseline;
   --    Halved is binary16, which holds half the bytes and is lossy by a
   --    measured amount.
   --  @param Values How it stores the values where that differs from the
   --    keys: attention reads a key through a dot product with the query,
   --    where a rounded element moves every score it enters, and a value
   --    through a weighted sum over the positions, where the roundings
   --    average out -- so the values bear a coarser storage than the keys.
   --    Same_As_Keys, the default, stores both alike; otherwise one of the
   --    packed storages beside a packed Cache -- q8 keys with q4 values, or
   --    the other way -- and any other pairing is refused as a shape.
   --  @param Paged Whether the session keeps its cache in the device's
   --    shared paged pool rather than a block of its own. It has no effect
   --    without the device backend, and a paged session holds no contiguous
   --    block, so a context shift over it is refused rather than slid.
   --  @param Status Success, Lifecycle_Model_Not_Ready, Arch_Context_Too_Large,
   --    Tensor_Shape_Mismatch for a pairing this does not store, or a
   --    memory diagnostic.
   procedure Open
     (Item           : in out Session;
      Source         : in out Model'Class;
      Context        : Natural := 0;
      Session_Bounds : Model_Runner.Limits.Session_Limits :=
        Model_Runner.Limits.Default_Session_Limits;
      Workers        : Model_Runner.Backend.CPU.Pool_Reference := null;
      Cache          : Cache_Precision := Exact;
      Status         : out Model_Runner.Errors.Error_Info;
      Values         : Value_Precision := Same_As_Keys;
      Paged          : Boolean := False);

   --  Open with an explicit attention tile, under the same ownership and limits as the original profile.
   --  @param Item Session to open; closed first.
   --  @param Source Prepared model, which must outlive the session.
   --  @param Context Context capacity; zero uses the model's own.
   --  @param Session_Bounds Limits applied to the request.
   --  @param Workers Worker pool, which must outlive the session, or null.
   --  @param Cache Key-cache precision.
   --  @param Status Success or the reason the session was refused.
   --  @param Values Value-cache precision.
   --  @param Paged Whether to request paged context storage.
   --  @param Query_Rows Attention tile, matching Plan_Session; eight or sixteen rows.
   procedure Open
     (Item           : in out Session;
      Source         : in out Model'Class;
      Context        : Natural := 0;
      Session_Bounds : Model_Runner.Limits.Session_Limits :=
        Model_Runner.Limits.Default_Session_Limits;
      Workers        : Model_Runner.Backend.CPU.Pool_Reference := null;
      Cache          : Cache_Precision := Exact;
      Status         : out Model_Runner.Errors.Error_Info;
      Values         : Value_Precision := Same_As_Keys;
      Paged          : Boolean := False;
      Query_Rows     : Positive);

   --  The hidden state the last evaluated position left behind.
   --
   --  This is what the model has made of everything it has read, after the
   --  final normalization and before the output projection turns it into a
   --  distribution over tokens. It is the vector an embedding is pooled
   --  from: two texts that mean the same thing leave similar ones, which the
   --  logits do not show, because the projection throws away everything
   --  except how much each token is favoured.
   --
   --  Refused before anything has been evaluated: there is no state to
   --  report then, and reporting the buffer as it happens to stand would be
   --  reporting zeros as though they meant something.
   --
   --  @param Item Session that has evaluated at least one token.
   --  @param Target Receives the state; must be Embedding elements long.
   --  @param Status Success, Lifecycle_Invalid_State when nothing has been
   --    evaluated, or Tensor_Shape_Mismatch.
   procedure Hidden_State
     (Item   : Session;
      Target : out Real_Array;
      Status : out Model_Runner.Errors.Error_Info);

   --  How this session stores its keys, and its values.
   --
   --  @param Item Session to inspect.
   --  @return The precision it was opened with.
   function Precision (Item : Session) return Cache_Precision;

   --  Return the value-cache precision actually held by this session.
   --  @param Item Session to inspect.
   --  @return The precision its values are stored in, which is the keys'
   --    unless the session was opened with another.
   function Value_Precision_Of (Item : Session) return Cache_Precision;

   --  Worker pool the session was opened with.
   --
   --  @param Item Session to inspect.
   --  @return Pool reference, or null for serial execution.
   function Workers
     (Item : Session) return Model_Runner.Backend.CPU.Pool_Reference;

   --  Record what phase a session is in.
   --
   --  The session knows it has been asked to evaluate and to sample; only
   --  the caller running the request knows whether a batch is a prompt being
   --  read or a reply being written, or how the request ended. Three of the
   --  seven states this type declares were reachable by nobody until the
   --  caller could say so.
   --
   --  Refused unless the session is open, so that a phase cannot be recorded
   --  against a session that has failed or closed.
   --
   --  @param Item Open session.
   --  @param Phase Phase to record.
   procedure Enter
     (Item  : in out Session;
      Phase : Session_State);

   --  Say where the prompt about to be read ends, a hint: a model that
   --  sizes what it holds per call by the prompt (Qwen4 on the device,
   --  whose rooms and cache there are made once for it rather than grown
   --  call by call) reads it; any other ignores it.
   --
   --  @param Item Open session.
   --  @param Last The position past the prompt's last token.
   procedure Expect_Prompt
     (Item : in out Session;
      Last : Natural);

   --  What an open session holds, by category.
   --
   --  @param Item Open session.
   --  @return The account, all zero before the session opens.
   function Accounting
     (Item : Session) return Model_Runner.Memory.Account;

   --  Close a session. Idempotent.
   --
   --  @param Item Session to close.
   procedure Close (Item : in out Session);

   --  Current state of a session.
   --
   --  @param Item Session to inspect.
   --  @return Session state.
   function State (Item : Session) return Session_State;

   --  Number of committed context positions.
   --
   --  @param Item Session to inspect.
   --  @return Committed position count.
   function Position (Item : Session) return Natural;

   --  How many leading positions of the text this session was never given:
   --  a draft reads only the end of a long prompt, and its position N is
   --  the text's N + Skipped. Zero after Open and after Reset.
   --
   --  @param Item Session to inspect.
   --  @return Positions of the text before this session's first.
   function Skipped (Item : Session) return Natural;

   --  Say how many leading positions of the text the session skips: for a
   --  session that holds nothing yet, or one just adopted from a snapshot,
   --  which does not keep the count, so its keeper restores it.
   --
   --  @param Item Session, empty or just adopted.
   --  @param Count Positions of the text before its first.
   procedure Set_Skipped (Item : in out Session; Count : Natural);

   --  Context capacity of a session.
   --
   --  @param Item Session to inspect.
   --  @return Capacity in tokens.
   function Capacity (Item : Session) return Natural;

   --  The context the device's room was counted for, which a session that
   --  names none is held to; nought where nothing was counted.
   --
   --  @param Item Prepared model.
   --  @return Positions.
   function Device_Context (Item : Model) return Natural;

   --  Deal a paged session on the device the pages it will need up to
   --  position Upto, now and in one reservation, rather than a batch at a
   --  time as the positions reach them. Each reservation that grows the
   --  device's cache holds the old buffer beside the new one until the
   --  rows are carried over, so a long prompt grown a batch at a time
   --  peaked at its cache and the one before it: Steelman-14B's 3,892
   --  tokens at 13.6 GB of a 15.6 GB part, which a draft model beside it
   --  ran out of. A session that is not paged on a device, or a position
   --  past its capacity, is left as it is; and dealing fails quietly, the
   --  pages then dealt as they are reached, as before.
   --
   --  @param Item Session to deal pages to.
   --  @param Upto Highest position the run will write.
   procedure Reserve_Ahead (Item : in out Session; Upto : Natural);

   --  The lowest position this session may be rewound to and still answer.
   --
   --  Zero for a session whose layers hold everything, which is every model
   --  that does not slide a window and every windowed one that has not
   --  filled a layer yet. A layer that has slid holds the newest positions
   --  and no others, so a rewind past what it holds leaves it unable to
   --  attend: the keys the window wants are the ones the slide dropped.
   --
   --  What a caller does with this is decide, and the two answers are both
   --  reasonable: rewind no further than this, or clear the context and
   --  read the whole thing again. This exists because the alternative is
   --  discovering the bound by getting a wrong answer -- llama.cpp met the
   --  same wall from the other side and answered it with `--swa-full`,
   --  which gives the memory back to keep the rewinding.
   --
   --  @param Item Session to inspect.
   --  @return The lowest safe position, or zero when any is safe.
   function Reusable_From (Item : Session) return Natural;

   --  Something told what every matrix product was given.
   --
   --  An importance matrix is a record of how much each input channel of
   --  each weight matrix actually carried over a corpus, and the only place
   --  that can be known is inside the engine, at the moment a product is
   --  about to happen. This is the seam: a session may be handed one of
   --  these, and it will be told the name of every weight matrix it
   --  multiplies by and the vectors it multiplies.
   --
   --  Nothing here computes anything with it. What a caller does with the
   --  vectors -- sum their squares, count them, write a file -- is the
   --  caller's, which is why this is an interface and not a switch: the
   --  engine's part is knowing which matrix it is about to read, and that is
   --  the part only the engine knows.
   --
   --  IT COSTS A NULL CHECK A PRODUCT when nothing is watching, which is
   --  every run that is not collecting a matrix.
   type Watcher is limited interface;

   --  One matrix product, before it happens.
   --
   --  @param Item The watcher.
   --  @param Which The weight matrix's name, as the file names it.
   --  @param Values The vectors about to be multiplied by it, laid out a
   --    row at a time.
   --  @param Rows How many vectors Values holds.
   procedure Note
     (Item   : in out Watcher;
      Which  : String;
      Values : Real_Array;
      Rows   : Element_Count) is abstract;

   --  One expert's product, before it happens: a stack of experts is one
   --  tensor in the file, and what a watcher wants is which expert of it
   --  a row was routed to -- llama-imatrix keeps a sum and a count an
   --  expert, under the stack's name. Told for every product, however few
   --  rows the expert was given, as the other runtime collects every
   --  routed product. A watcher that does not care is told nothing.
   --
   --  @param Item The watcher.
   --  @param Which The stack's name, as the file names it.
   --  @param Expert Which expert of the stack, from zero.
   --  @param Experts How many experts the stack holds.
   --  @param Values The vectors about to be multiplied by the expert, laid
   --    out a row at a time: the rows routed to it, and for the down
   --    projection their gated activations.
   --  @param Rows How many vectors Values holds.
   procedure Note_Expert
     (Item    : in out Watcher;
      Which   : String;
      Expert  : Natural;
      Experts : Positive;
      Values  : Real_Array;
      Rows    : Element_Count) is null;

   --  One architecture activation after its operation has completed.
   --  Physical identifies shared weights; Logical and Visit identify execution.
   --  The callback borrows Values only until it returns.
   --
   --  @param Item Observer receiving the activation.
   --  @param Which Reference operation name.
   --  @param Physical Stored layer, or zero for the final projection.
   --  @param Logical Execution step, including repeated visits.
   --  @param Visit One-based visit to the stored layer.
   --  @param Position Zero-based token position.
   --  @param Values Completed activation, with no retained ownership.
   procedure Note_State
     (Item : in out Watcher; Which : String; Physical, Logical : Natural;
      Visit : Positive; Position : Natural; Values : Real_Array) is null;

   --  Borrowed evaluation watcher retained by its caller while the session reports progress.
   type Watcher_Access is access all Watcher'Class;

   --  Have a session report every product to a watcher.
   --
   --  @param Item Session to watch.
   --  @param By The watcher, or null to stop.
   procedure Watch (Item : in out Session; By : Watcher_Access);

   --  Token committed at a position.
   --
   --  Used by interactive mode to check that a re-rendered conversation is an
   --  exact prefix extension of what the cache already holds.
   --
   --  @param Item Session to inspect.
   --  @param Index Zero-based position.
   --  @return Committed token, or No_Token when out of range.
   function Committed_Token (Item : Session; Index : Natural) return Token_Id;

   --  Note what row a committed position was given in place of its token's
   --  embedding: a digest of a picture's row, kept beside the history so
   --  that a prefix comparison can tell two pictures apart. Every picture's
   --  positions hold the same placeholder token, so the history alone took
   --  the second picture asked about at a position for the first.
   --
   --  A rewind forgets the notes past it and a reset all of them; a
   --  snapshot keeps them and Adopt reads them back, but a file written
   --  before they were kept holds none. A position without a note is one
   --  whose picture is not known.
   --
   --  @param Item Session the position is committed in.
   --  @param Position Zero-based position.
   --  @param Digest The row's digest; nought is no note.
   procedure Note_Row
     (Item     : in out Session;
      Position : Natural;
      Digest   : Interfaces.Unsigned_64);

   --  What row a committed position was noted as given.
   --
   --  @param Item Session to inspect.
   --  @param Position Zero-based position.
   --  @return The digest Note_Row noted, or nought where none was or the
   --    position is not committed.
   function Row_Note
     (Item : Session; Position : Natural) return Interfaces.Unsigned_64;

   --  What the position at an index turns by: the index itself in every
   --  part for a model whose positions have one, and for one whose
   --  positions have three -- Qwen3.5's -- what its mark says: a text
   --  token's three parts equal, and a picture's row its picture's start
   --  for time and its own row and column for the rest.
   --
   --  @param Item Session to inspect.
   --  @param Index Zero-based position.
   --  @return The place, or the index in every part where none is marked.
   function Turned_By
     (Item : Session; Index : Natural) return Model_Runner.Kernels.Rotary_Place;

   --  Evaluate one token and produce the next-token logits.
   --
   --  The cache position is reserved, every layer is evaluated, and the
   --  position is committed only after the whole token succeeded. A failure or
   --  a cancellation leaves the committed position count unchanged, so a
   --  partially written position is never readable as context.
   --
   --  @param Item Session to advance.
   --  @param Source Prepared model the session was opened on.
   --  @param Token Token to evaluate.
   --  @param Logits Raw vocabulary-sized logit vector, indexed from 0. No
   --    softmax is applied; the sampler consumes raw logits.
   --  @param Cancel Cancellation token, or null.
   --  @param Status Success, Generation_Context_Exhausted,
   --    Generation_Cancelled, Tokenizer_Invalid_Token_Id or a tensor
   --    diagnostic.
   procedure Evaluate
     (Item   : in out Session;
      Source : Model'Class;
      Token  : Token_Id;
      Logits : out Real_Array;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out Model_Runner.Errors.Error_Info);

   --  Evaluate, the logits written where the caller keeps them. The head
   --  writes them there itself rather than into the session's own row to
   --  be copied over, so a token's logits cross the memory once fewer on
   --  the stretch where the device waits for the next token.
   --
   --  @param Item Session to advance.
   --  @param Source Prepared model the session was opened on.
   --  @param Token Token to evaluate.
   --  @param Logits The caller's vocabulary-sized row; a null one or one
   --    of another length is refused as the array form refuses it.
   --  @param Cancel Cancellation token, or null.
   --  @param Status As the array form reports.
   procedure Evaluate
     (Item   : in out Session;
      Source : Model'Class;
      Token  : Token_Id;
      Logits : Model_Runner.Tensors.Real_Array_Access;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out Model_Runner.Errors.Error_Info);

   --  Successful native device attention calls in a looped decoder session.
   --  Other architectures report zero. Reset and Close clear the counter.
   --  @param Item Session to inspect.
   --  @return Number of completed device attention submissions.
   function Loop_Device_Attention_Runs (Item : Session) return Natural;

   --  Whether selected vocabulary projection is supported for this session.
   --  Currently requires native CPU Inkling integer arithmetic, row-major
   --  output weights, and no adapter or tensor observer.
   --  @param Item Session to inspect.
   --  @param Source Prepared model owning the session.
   --  @return True when Evaluate_Selected may be used.
   function Selected_Head_Available (Item : Session; Source : Model'Class) return Boolean;

   --  Evaluate a token while projecting only an explicitly allowed vocabulary.
   --  Selection must contain 1..256 strictly increasing vocabulary IDs.
   --  Unselected logits are Real'First and must be masked by the caller.
   --  Sparse rows are excluded from full-row rewind checkpoints; rewind may
   --  reconstruct from an earlier boundary. Complete_Logits restores a full
   --  distribution without evaluating the token again.
   --  @param Item Session to advance.
   --  @param Source Prepared model owning the session.
   --  @param Token Token to evaluate.
   --  @param Selection Sorted unique allowed token IDs.
   --  @param Logits Vocabulary-sized destination; only selected rows are meaningful.
   --  @param Cancel Cancellation token, or null.
   --  @param Status Success or the ordinary evaluation diagnostic; unsupported
   --    sessions and malformed selections return Tensor_Invalid_Shape before execution.
   procedure Evaluate_Selected
     (Item : in out Session; Source : Model'Class; Token : Token_Id;
      Selection : Model_Runner.Shares.Member_Rows; Logits : Model_Runner.Tensors.Real_Array_Access;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out Model_Runner.Errors.Error_Info);

   --  Evaluate with fused projection, softcap and lowest-ID greedy reduction.
   --  Full logits are retained; the caller must apply no additional penalties,
   --  masks or biases when using Winner. One forbidden ID supports BOS masking.
   --  @param Item Session to advance under the ordinary transaction contract.
   --  @param Source Prepared native CPU Inkling model, without runtime adapters.
   --  @param Token Input token to evaluate.
   --  @param Logits Receives the complete finished vocabulary row.
   --  @param Winner Lowest-ID maximum after softcap, or No_Token on failure.
   --  @param Forbidden Optional vocabulary ID to omit from the reduction.
   --  @param Cancel Existing cooperative cancellation token.
   --  @param Status Ordinary evaluation result; malformed requests fail before execution.
   procedure Evaluate_Greedy
     (Item : in out Session; Source : Model'Class; Token : Token_Id;
      Logits : Model_Runner.Tensors.Real_Array_Access; Winner : out Token_Id;
      Forbidden : Token_Id := Model_Runner.Tokenizer.No_Token;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out Model_Runner.Errors.Error_Info);

   --  Evaluate greedy verification rows while retaining complete logits.
   --  Use winners only without other masks, penalties or sampling biases.
   --  @param Item Existing decoder session.
   --  @param Source Prepared native CPU integer Inkling model.
   --  @param Tokens Tokens to evaluate in their original order.
   --  @param Logits Complete final vocabulary row.
   --  @param Every Complete vocabulary rows for every evaluated token.
   --  @param Winners Lowest-ID maximum for each row, excluding Forbidden.
   --  @param Forbidden One excluded token, or No_Token.
   --  @param Cancel Existing cooperative cancellation token.
   --  @param Status Structured shape, cancellation or evaluation result.
   procedure Evaluate_Greedy_Batch
     (Item : in out Session; Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array; Logits : out Real_Array;
      Every : Model_Runner.Tensors.Real_Array_Access;
      Winners : in out Model_Runner.Tokenizer.Token_Array;
      Forbidden : Token_Id := Model_Runner.Tokenizer.No_Token;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out Model_Runner.Errors.Error_Info);

   --  Logical layer inputs to expose to a native feature-conditioned drafter.
   --  The final logical index denotes the normalized output-head input.
   type Feature_Layers is array (Positive range <>) of Natural;

   --  Evaluate tokens and capture selected logical inputs without a tensor watcher.
   --  Features are token-major, then Layers order, then embedding channel. The
   --  caller owns the buffers, which must not overlap Logits or Every. Only a
   --  successful call publishes usable features; an evaluation error clears its
   --  requested extent. Capture-shape refusals leave buffers and state untouched.
   --  @param Item Existing target session, advanced transactionally.
   --  @param Source Prepared fixed-loop Inkling target.
   --  @param Tokens Consecutive input tokens within the ordinary batch limit.
   --  @param Layers Strictly increasing logical indices, at most sixteen.
   --  @param Features Caller-owned room for Tokens * Layers * Embedding values.
   --  @param Logits Final vocabulary row, as for Evaluate_Batch.
   --  @param Every Optional complete vocabulary rows for verification.
   --  @param Cancel Existing cooperative cancellation token.
   --  @param Status Existing shape, architecture, lifecycle or evaluation result.
   procedure Evaluate_Features
     (Item : in out Session; Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array; Layers : Feature_Layers;
      Features : Model_Runner.Tensors.Real_Array_Access; Logits : out Real_Array;
      Every : Model_Runner.Tensors.Real_Array_Access := null;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out Model_Runner.Errors.Error_Info);

   --  Capture the same feature taps while returning only greedy token IDs
   --  and the final complete logit row. At most eight tokens; normal model
   --  sampling/observer/adapter restrictions are checked by the caller.
   --  @param Item Existing session, advanced transactionally.
   --  @param Source Prepared native fixed-loop target.
   --  @param Tokens One through eight consecutive target inputs.
   --  @param Layers Required strictly increasing logical feature taps.
   --  @param Features Caller-owned feature rows, as for Evaluate_Features.
   --  @param Logits Complete final distribution.
   --  @param Winners One greedy ID per token, cleared on error.
   --  @param Forbidden Token excluded from greedy selection, normally BOS.
   --  @param Cancel Existing cooperative cancellation token.
   --  @param Status Shape, capability, lifecycle or evaluation result.
   procedure Evaluate_Feature_Winners
     (Item : in out Session; Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array; Layers : Feature_Layers;
      Features : Model_Runner.Tensors.Real_Array_Access; Logits : out Real_Array;
      Winners : in out Model_Runner.Tokenizer.Token_Array;
      Forbidden : Token_Id := Model_Runner.Tokenizer.No_Token;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out Model_Runner.Errors.Error_Info);

   --  Project one normalized row retained by the latest successful compact
   --  verification. Call before rewind or another evaluation invalidates it.
   --  @param Item Session retaining at most eight normalized rows.
   --  @param Source The same prepared target.
   --  @param Index Zero-based row in the last compact batch.
   --  @param Logits Complete vocabulary-sized result.
   --  @param Status Existing lifecycle/shape/product result.
   procedure Verification_Logits
     (Item : in out Session; Source : Model'Class; Index : Natural;
      Logits : Model_Runner.Tensors.Real_Array_Access; Status : out Model_Runner.Errors.Error_Info);

   --  Logical target inputs required by the prepared DSpark adapter.
   --  @param Source Prepared DSpark model.
   --  @return Its ordered four target taps; empty for other architectures.
   function Draft_Feature_Layers (Source : Model'Class) return Feature_Layers;

   --  Borrow the session's bounded target-feature workspace. The caller
   --  must not free or retain it past Close, or use it concurrently.
   --  @param Item DSpark session owning the storage.
   --  @return Room for up to 512 token-major rows, or null for other sessions.
   function Draft_Feature_Room (Item : Session) return Tensors.Real_Array_Access;

   --  Commit target-derived context keys, values and Markov features.
   --  No prefix state becomes visible unless every layer succeeds.
   --  @param Item DSpark session to append to.
   --  @param Source Its prepared drafter model.
   --  @param Tokens Accepted target tokens, at most 512.
   --  @param Features Token-major four-tap rows, then embedding channels.
   --  @param Cancel Optional cancellation request.
   --  @param Status Success, or a structured refusal with the prefix intact.
   procedure Inject_Draft_Context
     (Item : in out Session; Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array;
      Features : Model_Runner.Tensors.Real_Array_Access;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out Model_Runner.Errors.Error_Info);

   --  Run one DSpark block and its recurrent Markov correction, greedily.
   --  The anchor is the target's already sampled next token. Proposals
   --  never commit context; the target verifier accepts and injects them.
   --  @param Item DSpark session holding the accepted target prefix.
   --  @param Source Its prepared drafter model.
   --  @param Anchor Target's assured next token.
   --  @param Tokens Receives one to seven proposed continuations.
   --  @param Every Optional corrected logits, token-major, for diagnostics.
   --  @param Cancel Optional cancellation request.
   --  @param Status Success, or failure without changing committed context.
   procedure Propose_Draft_Block
     (Item : in out Session; Source : Model'Class;
      Anchor : Model_Runner.Tokenizer.Token_Id;
      Tokens : out Model_Runner.Tokenizer.Token_Array;
      Every : Model_Runner.Tensors.Real_Array_Access := null;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out Model_Runner.Errors.Error_Info);

   --  Materialize the current full distribution after selected projection.
   --  No token or cache position is added. A non-sparse session is unchanged.
   --  @param Item Session holding a successfully committed sparse row.
   --  @param Source Prepared model owning the session.
   --  @param Logits Receives the vocabulary distribution when a sparse row existed.
   --  @param Status Success or a projection/lifecycle diagnostic.
   procedure Complete_Logits
     (Item : in out Session; Source : Model'Class; Logits : Model_Runner.Tensors.Real_Array_Access;
      Status : out Model_Runner.Errors.Error_Info);

   --  Where a given row stands in its picture, for a model whose
   --  positions have three parts: its row and column in the picture's
   --  grid, whether it is the picture's first or last row, and -- on the
   --  last -- how far past the picture's start a text token after it
   --  stands, which the Qwen-VL family sets at the longer side of the
   --  grid rather than at the number of rows. A model with one-part
   --  positions reads none of this.
   --
   --  @field Row Picture-grid row coordinate for a supplied visual row.
   --  @field Column Picture-grid column coordinate for a supplied visual row.
   --  @field First Whether this is the picture's first supplied row.
   --  @field Last Whether this is the picture's final supplied row.
   --  @field Advance Text-position advance after the picture, based on grid extent rather than row count.
   type Row_Place is record
      Row, Column : Natural := 0;
      First, Last : Boolean := False;
      Advance     : Natural := 0;
   end record;

   --  Per-visual-row picture coordinates indexed in the same space as the supplied row buffer.
   type Row_Places is
     array (Model_Runner.Numerics.Element_Count range <>) of Row_Place;
   --  Borrowed coordinate metadata retained while its visual rows are evaluated.
   type Row_Places_Access is access Row_Places;

   --  Rows given in place of embeddings, for the positions of a batch that
   --  hold one token: a picture's rows behind its marker. Places, where
   --  given, says where each row stands in its picture, indexed as Rows
   --  are; null leaves every row at its own position in the sequence.
   --
   --  @field Token Token whose positions consume the supplied rows in place of ordinary embeddings.
   --  @field Rows Borrowed visual and optional deepstack coordinates supplied for matching positions.
   --  @field First Index of the first supplied row coordinate to consume.
   --  @field Places Optional picture-grid positions; null uses ordinary sequence positions.
   type Given_Rows is record
      Token  : Model_Runner.Tokenizer.Token_Id := Model_Runner.Tokenizer.No_Token;

      --  A second token the same rows stand behind, taken in the same
      --  order: a video's, where a picture's is the first. No_Token for
      --  none.
      Second : Model_Runner.Tokenizer.Token_Id := Model_Runner.Tokenizer.No_Token;
      Rows   : Model_Runner.Tensors.Real_Array_Access := null;
      First  : Model_Runner.Numerics.Element_Count := 0;
      Places : Row_Places_Access := null;

      --  Whether the rows of a run attend causally, as text does, or
      --  both ways within the run, as Gemma 3's picture does.
      Causal : Boolean := False;

      --  How many deepstack rows stand beside each row, Qwen3-VL's: a row
      --  is then the embedding's width times one more than this, the row
      --  the token stands as first, and the one after it added to the
      --  position's state after the first layer, the next after the
      --  second, and on.
      Stacked : Natural := 0;
   end record;

   --  Empty embedding substitution; all positions use their ordinary token embeddings.
   No_Given_Rows : constant Given_Rows := (others => <>);

   --  Largest number of tokens one batched call will evaluate. A batch holds
   --  activations for every token in it, so this bounds that working set
   --  rather than letting a long prompt decide it.
   --
   --  Five hundred and twelve, which is where the device measures fastest
   --  and is what llama.cpp uses for the same job. A batch is one pass over
   --  the weights, so a 1419-token prompt is three passes here where a
   --  batch of a hundred and twenty-eight made twelve; the weights are
   --  nineteen per cent of a device prompt and this is most of what that
   --  buys. Above five hundred and twelve it goes back: 1.027 s at a
   --  thousand and twenty-four against 0.987 at five hundred and twelve,
   --  which is the activations of a batch outgrowing something they were
   --  fitting in.
   --
   --  What it costs is that working set: five hundred and twelve positions
   --  of the widest vector a layer holds, which for this model is the
   --  5632-wide feed-forward and eleven megabytes.
   Max_Batch : constant := 512;

   --  And the most a model whose mixture is split between the device and
   --  the processor takes at once. A long batch of it streams every layer's
   --  expert stacks to the device, once a batch -- a batch of five hundred
   --  and twelve copied qwen3.6-35b-a3b's eighteen gigabytes three times
   --  over for a prompt of 1302 -- and the experts see more positions each,
   --  which is what their tiles are slow for the want of.
   Streamed_Batch : constant := 2048;

   --  And a split dense model's: half as long. Its answers and streamed
   --  matrices are device memory the weights give up, and ThinkingCap's
   --  prompt of 3,972 read in 51.0 s at this length against 49.1 at the
   --  mixture's, with 0.57 GB more of the model on the device and its
   --  tokens 3.46 -> 3.55 a second.
   Dense_Streamed_Batch : constant := 1024;

   --  The most one batched call evaluates for this model: Streamed_Batch
   --  where its mixture is split, Dense_Streamed_Batch where a dense model
   --  is, Max_Batch otherwise.
   --
   --  @param Item Loaded model.
   --  @return Positions one call takes at most.
   function Batch_Limit (Item : Model'Class) return Positive;

   --  The most one batched call evaluates from Depth on: Batch_Limit, and
   --  for a split model fewer the deeper the batch reads -- a dense one's
   --  past 16,384, a mixture's past 56,000. Each of
   --  its layers is one submission over the batch, and the kernel resets a
   --  device that takes one for more than its lockup timeout -- on recent
   --  Linux two seconds a queue, compute among them. ThinkingCap's longest
   --  at a thousand and twenty-four positions was 1.17 s from depth 13,312
   --  and 1.31 s from 16,384, about 0.57 s and 0.045 s a thousand positions
   --  of depth; at two thousand and forty-eight they ran to 2.8 s and the
   --  device was reset. The batch is kept to what took 1.31 s, in steps of
   --  sixty-four positions.
   --
   --  @param Item Loaded model.
   --  @param Depth Positions the session holds before the batch.
   --  @return Positions one call takes at most from there.
   function Batch_Limit (Item : Model'Class; Depth : Natural) return Positive;

   --  Evaluate several consecutive tokens in one pass.
   --
   --  This is how a prompt is consumed. Every token in the batch shares one
   --  pass over the weights, and reading and decoding those weights is what
   --  a forward pass actually spends its time on, so a batch of N costs far
   --  less than N single tokens. Only the last token's logits are produced:
   --  a prompt is consumed to establish context, and the intermediate
   --  distributions are not used.
   --
   --  Each token is computed exactly as it would be alone, in the same order,
   --  so a batch produces the same bits as the same tokens evaluated one at a
   --  time. Attention stays causal: token K of the batch sees the committed
   --  context and batch tokens 0 through K, and nothing after it.
   --
   --  Either every token commits or none does. A cancelled or failed batch
   --  leaves the cache describing exactly the context that preceded it.
   --
   --  @param Item Session to advance.
   --  @param Source Prepared model.
   --  @param Tokens Tokens to evaluate, at most Max_Batch of them.
   --  @param Logits Distribution after the last token of the batch.
   --  @param Cancel Cancellation token, observed between layers.
   --  @param Status Success, Generation_Cancelled, Generation_Context_Exhausted,
   --    Tokenizer_Invalid_Token_Id, Tensor_Shape_Mismatch, Lifecycle_Invalid_State
   --    or Memory_Allocation_Failed.
   --  @param States Receives the hidden state of every position of the
   --    batch, Embedding elements each, or null to keep only the last
   --    position's. Only a caller pooling over the positions of a text
   --    wants them, and only that caller should pay for writing them out.
   --  @param Every Receives the logits of every position of the batch,
   --    Vocabulary elements each, or null for only the last position's.
   --    What this costs is the output projection once per position, which
   --    is the largest matrix in the model: a caller that does not need
   --    them should not ask. A caller checking what another model proposed
   --    does need them, because the answer at each position is the whole
   --    question.
   --  @param Beside The sessions rows one and up belong to, where this is a
   --    round of several sequences rather than a batch of one sequence's
   --    positions. Empty for a batch. Every row of the pass -- the
   --    normalizations, the rotation, the gated middle, the joins -- was
   --    already a row at a time, and the products were already over the
   --    whole batch. See docs/serving-several-sequences.md.
   --  @param Shares How many rows each member of a round contributes, in
   --    the members' order, or empty for one apiece. A member reading a
   --    prompt contributes its length and a member carrying on contributes
   --    one, and the two travel in the same pass: a row is a member and a
   --    position and nothing in an evaluation cares which kind it is.
   --    Ignored for a batch, whose rows are all one session's.
   --  @param Given Rows standing in for embeddings: at every position of
   --    the batch whose token is Given.Token, the next of Given.Rows --
   --    Embedding elements apiece, counting from row Given.First -- is
   --    the position's input, as it is, unscaled. This is how a picture
   --    reaches the model: the template writes a marker token wherever
   --    one stands, the encoder's rows are handed here, and the model
   --    reads them where it would have read the marker's embedding.
   --  @param Givens For a round, the rows given a member in the members'
   --    order, read in place of Given; see Evaluate_Round.
   --  @param Normalized Whether States are each position's state through
   --    the final normalization, as an embedding pools them, or as the
   --    last layer left them, as a diffusion model's text encoder hands
   --    them on: Qwen-Image 2.1 reads Qwen3-VL's rows before its norm.
   procedure Evaluate_Batch
     (Item   : in out Session;
      Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array;
      Logits : out Real_Array;
      States : Model_Runner.Tensors.Real_Array_Access := null;
      Every  : Model_Runner.Tensors.Real_Array_Access := null;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Given  : Given_Rows := No_Given_Rows;
      Normalized : Boolean := True;
      Status : out Model_Runner.Errors.Error_Info);

   --  Score a text a reranker has embedded: the pooled state through the
   --  head the model carries, as the other runtime builds it -- a dense and
   --  a tanh where the file has the dense, then the rows down to the
   --  scores; for Qwen3 a softmax over its "yes" and "no" rows -- and the
   --  first of them, how relevant the text is to what it was joined to.
   --  Meaningful only where Config's pooling is Pool_Rank; the products run
   --  on the session's backend. Arch_Missing_Tensor where the file carries
   --  no rows to score with.
   --
   --  @param Item   A session of the model.
   --  @param Source The model, which carries the scoring head.
   --  @param Pooled The pooled state of the text, the embedding's width.
   --  @param Score  The relevance, out.
   --  @param Status Success, or why not.
   procedure Rank
     (Item   : in out Session;
      Source : Model'Class;
      Pooled : Real_Array;
      Score  : out Real;
      Status : out Model_Runner.Errors.Error_Info);

   --  What a session has committed, as bytes.
   --
   --  A prompt costs what it costs to read: on this machine a thousand
   --  tokens is tens of seconds of prefill, where its cache is tens of
   --  megabytes. Keeping that and handing it back next time is the
   --  difference between waiting for the model to re-read a document and
   --  not.
   --
   --  Only the committed positions are written, not the capacity: a session
   --  with room for two thousand tokens and fifty in it produces fifty. The
   --  bytes name the model they belong to, the shape of the cache and the
   --  precision it is held in, and Adopt refuses anything that does not
   --  match rather than reading one model's attention into another's.
   --
   --  Bytes rather than a file, because this package interprets what a
   --  model says and units that do that may not reach the filesystem. Where
   --  the bytes go is the caller's business.
   --
   --  @param Item Session to write out.
   --  @param Source Model it was opened on.
   --  @param Into Newly allocated bytes; the caller frees them. Null on
   --    failure.
   --  @param Status Success, Lifecycle_Invalid_State, or
   --    Memory_Allocation_Failed.
   procedure Snapshot
     (Item   : in out Session;
      Source : Model'Class;
      Into   : out Model_Runner.Bytes.Byte_Array_Access;
      Status : out Model_Runner.Errors.Error_Info);

   --  Read a snapshot back into an open session.
   --
   --  The session is reset first, so a failure leaves nothing of either the
   --  old contents or the new: a session half filled would be a
   --  conversation that never happened.
   --
   --  A snapshot is untrusted input. Every field is range checked against
   --  the model and the session it is being read into, and any mismatch is
   --  refused. What cannot be checked is whether the contents mean
   --  anything: bytes that match the model and the shape are read, and what
   --  they say the model was thinking is what the model will think.
   --  Adopting a file is trusting whoever wrote it with the conversation.
   --
   --  @param Item Open session to fill.
   --  @param Source Model it was opened on.
   --  @param From Bytes a Snapshot produced.
   --  @param Status Success, Lifecycle_Cache_Unreadable or
   --    Lifecycle_Cache_Mismatched.
   procedure Adopt
     (Item   : in out Session;
      Source : Model'Class;
      From   : Model_Runner.Bytes.Byte_Array;
      Status : out Model_Runner.Errors.Error_Info);

   --  A number identifying the model a saved session belongs to.
   --
   --  It is the validated shape -- every width, count and identifier the
   --  cache's layout depends on -- together with the size of the tensor
   --  data and a sample of its bytes, plus full content/descriptor identity for merged adapters.
   --  That identifies a model file; it does
   --  not verify one, and it is not meant to. Two files that agree on all
   --  of it are the same model for the purposes of a cache.
   --
   --  @param Item Prepared model.
   --  @return The fingerprint, or zero before preparation.
   function Fingerprint (Item : Model) return Interfaces.Unsigned_64;

   --  Whether this model's weights are the file's own pages.
   --
   --  True when the model was prepared from a mapped source and nothing was
   --  copied: the weights cost address space rather than memory, and are
   --  read as they are touched. False when they were read into an arena,
   --  which is what a source that cannot be mapped, or a device that wants
   --  the host's own pointer, leads to.
   --
   --  @param Item Prepared model.
   --  @return True when the weights are borrowed rather than held.
   function Weights_Mapped (Item : Model) return Boolean;

   --  The bytes of the copy the weights were rewritten into at load --
   --  panels or binary32 -- or zero where they were read as the file has
   --  them.
   --
   --  @param Item Prepared model.
   --  @return The copy's size in bytes.
   function Repacked_Bytes (Item : Model) return Interfaces.Unsigned_64;

   --  The bytes of panels a load mapped from the panel cache rather than
   --  wrote, or zero where it wrote them or wrote none.
   --
   --  @param Item Prepared model.
   --  @return The mapped panels' size in bytes.
   function Panels_Cached (Item : Model) return Interfaces.Unsigned_64;

   --  How long the rewrite of the weights took at load, zero where there
   --  was none.
   --
   --  @param Item Prepared model.
   --  @return The time in nanoseconds.
   function Repack_Time (Item : Model) return Model_Runner.Clocks.Nanoseconds;

   --  Drop the oldest positions and slide the rest down.
   --
   --  What it is for is a context that has filled. A run that stops there
   --  has stopped for want of room rather than for want of anything to say,
   --  and the usual answer is to forget the beginning of the conversation:
   --  the first Keep positions stay -- a beginning-of-text marker and
   --  whatever else the caller must not lose -- the Drop after them go, and
   --  everything later moves down to close the gap.
   --
   --  The keys move with it. A key was rotated for the position it was
   --  written at, and its new position is Drop earlier, so each moved key is
   --  turned back by the angle Drop stands for. Values carry no position and
   --  are copied as they are. Without that turn the cache would describe
   --  positions the text no longer has, and the model would attend to a
   --  conversation whose words had moved but whose places had not -- which
   --  produces fluent text about nothing in particular, and no error.
   --
   --  What this loses is more than what it drops, and the difference is
   --  worth stating. The keys and values that stay were computed while the
   --  dropped tokens were still there: every one of them is the model's
   --  reading of its position in a context that included them. Moving them
   --  down renumbers their positions; it does not recompute them. So a
   --  shifted context is not the context the same remaining tokens would
   --  have produced on their own, and this is an approximation rather than
   --  an equivalence -- a good one in practice, which is why every runtime
   --  that offers a rolling context offers this one, and still an
   --  approximation.
   --
   --  The alternative is to re-read the retained tokens, which is exact and
   --  costs a prefill. Nothing here does that automatically either: which
   --  of the two a caller wants depends on what the run is for, and both
   --  are the caller's to choose.
   --
   --  @param Item Session to shift.
   --  @param Source The model it was opened on, for the rotation the keys
   --    have to be turned back by.
   --  @param Keep How many positions at the front to leave in place.
   --  @param Drop How many to remove after those.
   --  @param Status Success, Lifecycle_Invalid_State when the session is not
   --    open, or Tensor_Shape_Mismatch when Keep and Drop do not fit inside
   --    what is committed.
   procedure Shift
     (Item   : in out Session;
      Source : Model'Class;
      Keep   : Natural;
      Drop   : Positive;
      Status : out Model_Runner.Errors.Error_Info);

   --  Give back the last few committed positions.
   --
   --  What it is for is checking: a caller that evaluated several tokens on
   --  the strength of a guess, and found the guess wrong partway, has to put
   --  the context back to where the guess stopped being right. Everything
   --  after Position becomes uncommitted and is overwritten by whatever is
   --  evaluated next; nothing is released and nothing is cleared, because a
   --  position that is not committed is never read.
   --
   --  Going forward is not rewinding and is refused: the positions between
   --  where a session is and where it would be have no keys and no values,
   --  and a session that claimed them would attend to arithmetic nobody did.
   --
   --  @param Item Session to rewind.
   --  @param Position Committed position to go back to, at most the current
   --    one.
   --  @param Status Success, Lifecycle_Invalid_State when the session is not
   --    open, or Tensor_Shape_Mismatch when the position is ahead of it.
   procedure Rewind
     (Item     : in out Session;
      Position : Natural;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Keep a hybrid's linear states as they stand, at the committed
   --  position, beside the ring: a point Rewind can go back to however far
   --  it lies behind. Marked where a prompt has been read and before the
   --  answer to it, it is where the next turn of a conversation can pick up
   --  -- the conversation rendered again agrees with the session up to the
   --  answer, and the answer as the template writes it seldom agrees with
   --  the answer as it was generated. It costs a copy of every linear
   --  layer's state: on the device, into the slot Hold_Checkpoints gives
   --  the session there, or read back to the host where it has none.
   --  Inkling retains the same boundary in one existing rewind slot,
   --  and optionally an earlier fallback in a second slot; two more
   --  rotate, a fifth keeps the boundary the last mark replaced, and a
   --  sixth the front (Front). Restoration still requires reachable
   --  KV history; otherwise Rewind reconstructs the prefix.
   --  Nothing for other architectures without linear layers.
   --
   --  @param Item Open session.
   --  @param Fallback Store the earlier Inkling prefix boundary; ignored by other architectures.
   --  @param Front Store where the conversation's own part begins (the
   --    front sessions of one kind share: tools, rules), which a session
   --    that adopts another's kept prompt restores; Inkling only.
   --  @param Tools Store where the tools a session's helpers are offered
   --    too end, before those only it is (delegate): a helper adopting
   --    the session's kept prompt parts from it there; Inkling only.
   procedure Mark_Checkpoint
     (Item : in out Session; Fallback : Boolean := False; Front : Boolean := False; Tools : Boolean := False);

   --  Give a hybrid session's seat on the device a slot past its ring for
   --  its checkpoints, so that Mark_Checkpoint copies there rather than
   --  read 150 MB home through the mapping -- 0.67 s of every turn of a
   --  ThinkingCap conversation. Asked once a session carries a
   --  conversation on; a seat already taken is given up and taken again
   --  the larger. Nothing for an architecture without linear layers.
   --
   --  @param Item Open session.
   procedure Hold_Checkpoints (Item : in out Session);

   --  Whether the session's checkpoint is kept on the device, in the slot
   --  Hold_Checkpoints gave it, rather than on the host.
   --
   --  @param Item Session to ask.
   --  @return True where Mark_Checkpoint last copied there.
   function Checkpoint_On_Device (Item : Session) return Boolean;

   --  Whether the block past the stack has drafted on the device, its
   --  rows in its own pages there, since the session last put them out
   --  of step.
   --
   --  @param Item Session to ask.
   --  @return True where the device holds rows of the block.
   function Drafts_On_Device (Item : Session) return Boolean;

   --  The furthest along of the positions at or before Position this
   --  session can be rewound to: Position itself for a session that keeps
   --  every position, within the ring or at the checkpoint for a hybrid's,
   --  and no further back than a sliding window still holds -- nought
   --  where none can be reached.
   --
   --  @param Item Open session.
   --  @param Position The position wanted.
   --  @return A position Rewind takes.
   function Rewind_Point (Item : Session; Position : Natural) return Natural;

   --  Keep the last few positions' states, so that a hybrid session can
   --  be rewound.
   --
   --  A linear layer's state summarizes everything before it and cannot
   --  be walked back, so a session of a hybrid architecture keeps the
   --  states as they were after each of the last Count positions, in a
   --  ring, and Rewind restores the one it is asked for -- which is what
   --  checking a draft needs: a few positions back, never further. A
   --  session keeping none refuses every rewind but to where it stands.
   --  What it costs is a copy of every linear layer's state a position,
   --  which is why it is asked for and not done. Nothing for an
   --  architecture without linear layers, which rewinds as it always did.
   --
   --  @param Item Open session.
   --  @param Count How many positions back a rewind may reach; nought to
   --    keep none.
   --  @param Status Success, Lifecycle_Invalid_State or
   --    Memory_Allocation_Failed.
   procedure Keep_States
     (Item   : in out Session;
      Count  : Natural;
      Status : out Model_Runner.Errors.Error_Info);

   --  How many positions back this session may be rewound; every position
   --  for an architecture without linear layers.
   --
   --  @param Item Open session.
   --  @return The count Keep_States was given, or Natural'Last where a
   --    rewind reaches anywhere.
   function States_Kept (Item : Session) return Natural;

   --  What the device will not do with this session, and the two numbers
   --  that say why.
   --
   --  Three things keep a session's attention off the device, and a run
   --  that meets one is slower than it looks from outside: the products
   --  stay there, every number the run reports reads as it does when the
   --  whole model runs there, and the attention it is waiting on is on
   --  the processor. They are asked as one because they are one question
   --  -- what will the device not do with this model -- and because a
   --  model that meets two should be told the one that decides.
   --
   --  Heads_Past_Room first: a head wider than the room the kernels keep
   --  is attended on the processor whatever the cache is kept in, so
   --  nothing else about the cache matters. Then Packed_Heads_Unread,
   --  which is the packed kernel's own rule -- it reads four elements of
   --  a row at a time out of one word, so a head is a whole number of
   --  fours -- and asked only of a session holding its cache packed.
   --  Then Context_Past_Bound, which is the size rather than the shape:
   --  a device states how much of one storage buffer a shader may be
   --  given, and the cache proper is one buffer of four bytes an element
   --  -- its half-precision copy being another of two, which is never
   --  the one that decides.
   --
   --  Then Blocks_All_Held, which is not the session's shape or size at
   --  all but the company it keeps: the cache is dealt in sixteen blocks,
   --  every one of them is another session's, and none had gone unasked
   --  long enough to be turned out. That is the one answer here that may
   --  be different a moment later, and a session that gets it is asking
   --  too late rather than asking for too much.
   --
   --  Device_Takes_All where the backend is not the device, or where it
   --  will do all four.
   --  @enum Device_Takes_All The current backend imposes none of these device-cache restrictions.
   --  @enum Heads_Past_Room A required attention head exceeds the device kernel's available head width.
   --  @enum Packed_Heads_Unread Packed cache head widths do not satisfy the device kernel's shape rule.
   --  @enum Context_Past_Bound The session's cache would exceed one device storage-buffer limit.
   --  @enum Blocks_All_Held Every device cache block is held by another recently used session.
   type Device_Limit is
     (Device_Takes_All, Heads_Past_Room, Packed_Heads_Unread,
      Context_Past_Bound, Blocks_All_Held);

   --  Explain the current device-cache admission constraint with the requested and available capacities.
   --  @param Item Open session.
   --  @param Why Receives which of them, or Device_Takes_All.
   --  @param Asked Receives what this model or session asks for: the
   --    wider of the two head widths for the first two, and the bytes
   --    the context would take for the third.
   --  @param Kept Receives what the device keeps: the room for a head
   --    for the first, the value head's width for the second -- the two
   --    a reader needs to see the rule -- and the bytes one buffer holds
   --    for the third.
   procedure Device_Room
     (Item  : Session;
      Why   : out Device_Limit;
      Asked : out Interfaces.Unsigned_64;
      Kept  : out Interfaces.Unsigned_64);

   --  Whether this session's cache is in a block of the device's, and
   --  its ring of states in a seat of the device's room, at this moment.
   --
   --  There are sixteen of each and a session takes one the first time it
   --  writes there, keeps it while anything else can be given one, and
   --  loses it where a session that has asked more recently finds every
   --  one held. A server deciding what to admit, or what to close, had no
   --  way to ask: --show-stats counts what was turned over once the run
   --  is done, which says what happened and not what is.
   --
   --  Both are False for a session on the processor, for one the device
   --  has refused, and for one that has not evaluated anything yet.
   --
   --  @param Item Open session.
   --  @return True where it holds a block of the device's cache.
   function Holds_Block (Item : Session) return Boolean;

   --  Whether the device holds this session's cache in pages rather than
   --  one block, and the pages have been dealt: true only for a session
   --  opened Paged on a device that has written to it, which is what tells
   --  a paged session that reached the device from one that fell back to
   --  the host.
   --
   --  @param Item Open session.
   --  @return True where it holds pages of the device's cache.
   function Holds_Pages (Item : Session) return Boolean;

   --  The same for a seat in the device's room of rings, which a hybrid
   --  takes for its ring of linear states and no other architecture asks
   --  for at all.
   --
   --  @param Item Open session.
   --  @return True where it holds a seat.
   function Holds_Seat (Item : Session) return Boolean;

   --  How many of the sixteen are held, by any session.
   --
   --  What a server reads to know whether the next caller will be dealt
   --  in or will turn somebody out. Zero where no device is open.
   --
   --  @return Blocks of the device's cache held by any session.
   function Blocks_Held return Natural;

   --  How many pages of the device's cache are held, by any paged session.
   --
   --  What tells the capacity a paging buys: a session that has filled a
   --  fraction of its context holds a fraction of the pages a block would,
   --  so this is small where a block-dealt session of the same context
   --  would hold its whole worth. Zero where no device is open and where
   --  no session is paged.
   --
   --  @return Pages of the device's cache held by any session.
   function Pages_Held return Natural;

   --  Set how many positions of one layer a page of the device's cache
   --  holds. A session filling little of its context wastes at most a page
   --  short of a whole one, so a smaller page holds more sessions in less;
   --  a larger one carries a narrower table and grows less often. The
   --  default is sixty-four.
   --
   --  Ignored while any page is held -- the pool serves one page size at
   --  once -- and ignored for a size that is not a power of two of at
   --  least sixteen, which the shift-and-mask addressing and the matrix
   --  instruction's tile require.
   --
   --  @param Positions Positions a page holds: a power of two, 16 or more.
   procedure Set_Page_Size (Positions : Positive);

   --  And seats of its room of rings.
   --
   --  @return Seats held by any session.
   function Seats_Held return Natural;

   --  Whether the model carries a block past its stack for drafting the
   --  token after the next, and the session can run it: a hybrid file's
   --  nextn block, and a session holding its cache exactly.
   --
   --  @param Item Open session.
   --  @return True where Draft_Next may be called.
   function Drafts_Next (Item : Session) return Boolean;

   --  What a reply drafting from the block learned of its rounds, kept by
   --  the session for the next: the length its rounds go back to after a
   --  miss, and what a round of each length cost (Generation.Note_Base).
   --  Learned afresh every reply, Mellum's spent its first rounds at
   --  lengths it had already found slower.
   Draft_Memo_Lengths : constant := 8;
   --  Retained speculative-round measurements indexed by proposal length.
   type Draft_Memo_Times is array (1 .. Draft_Memo_Lengths) of Long_Float;
   --  Session-retained adaptation measurements reused by later replies from the same draft source.
   --  @field Ns Accumulated measured round cost in nanoseconds for each proposal length.
   --  @field Rounds Measured round count for each proposal length.
   --  @field Cost_Position Prefix position associated with the last retained timed drafting decision.
   --  @field Cost_Plain_Hold Retained interval during which the last cost decision keeps plain generation.
   type Draft_Memo is record
      --  Nought where nothing is learned yet.
      Base   : Natural := 0;
      Ns     : Draft_Memo_Times := [others => 0.0];
      Rounds : Draft_Memo_Times := [others => 0.0];
      --  Last timed Inkling decision, bounded to the same draft source and nearby prefix.
      Cost_Source : Natural := 0; --  1: DSpark, 2: hashed context.
      Cost_Position : Natural := 0;
      Cost_Plain_Hold : Natural := 0;
   end record;

   --  Return the session's retained speculative-round timing and adaptation memo.
   --  @param Item Session.
   --  @return What its replies learned of their rounds so far.
   function Draft_Memo_Of (Item : Session) return Draft_Memo;

   --  Retain this reply's speculative-round measurements for the session's next reply.
   --  @param Item Session.
   --  @param Memo What this reply learned, for the next.
   procedure Keep_Draft_Memo (Item : in out Session; Memo : Draft_Memo);

   --  Whether a session of this model can be rewound past what a round
   --  proposed, which drafting needs: every architecture but those whose
   --  linear layers read one state (One_State_Slot).
   --
   --  @param Item A prepared model.
   --  @return True where drafting may run.
   function Rewinds_Drafts (Item : Model) return Boolean;

   --  The most positions a drafted round of this session may check at
   --  once: Max_Batch, or for a Qwen4 session whose trunk splits -- or
   --  may yet -- what the device's ring of states holds a rewind for
   --  (Qwen4_Split_Ring less one). A longer round went to the processor,
   --  the device's states brought home first, every round: drafting that
   --  adapted to five read 1.4-6.2 tokens a second.
   --
   --  @param Item An open session.
   --  @return Positions.
   function Round_Most (Item : Session) return Positive;

   --  Whether a Qwen4 model was prepared for the device, where its trunk
   --  splits for generation.
   --
   --  @param Item A prepared model.
   --  @return True for a qwen4exp model prepared for the device.
   function Qwen4_On_Device (Item : Model) return Boolean;

   --  QSA raw and pooled key storage and successful logical copies in
   --  bytes since session reset. Device peak excludes allocator padding.
   type QSA_Statistics is record
      Host_Bytes, Peak_Device_Bytes, Uploaded, Downloaded : Interfaces.Unsigned_64 := 0;
   end record;

   --  Return zero counters for a session without a Qwen4 index.
   --  @param Item A session.
   --  @return Its index's counters.
   function QSA_Usage (Item : Session) return QSA_Statistics;

   --  What a draft from the block past the stack costs against a token:
   --  the bytes the block and the output head read, over the bytes the
   --  stack and the head read -- a mixture's experts counted at the share
   --  a token uses. A draft is worth a round only where this is small: on
   --  Qwen3.5-4B it is a sixth and drafting gains a third; on the 0.8B the
   --  head is a third of the file, and drafting at any length loses.
   --
   --  @param Item A prepared model.
   --  @return The share, or 1.0 where the model has no block past it.
   function Draft_Share (Item : Model) return Float;

   --  The bytes of weights a token reads: the stack and the output head, a
   --  mixture's experts at the share a token uses. What a draft saves is
   --  passes over these, and a small model's token is its fixed costs more
   --  than its bytes -- Qwen3.5-0.8B's draft loses at every length even with
   --  its share a ninth -- so a draft is worth asking for unasked only past
   --  a size.
   --
   --  @param Item A prepared model.
   --  @return Bytes, or zero for a model with no layers.
   function Token_Bytes (Item : Model) return Float;

   --  How wide the state the block past the stack takes in is: the
   --  embedding, or Qwen4's every residual stream side by side -- what
   --  Last_State, Evaluate_Batch's States, Draft_Next and Feed_Next carry
   --  a position.
   --
   --  @param Item A prepared model.
   --  @return Numbers a position's state holds.
   function Next_State_Width (Item : Model) return Natural;

   --  The final state of the last position this session evaluated, as
   --  the output head read it: what the block past the stack takes in
   --  beside the next token's embedding.
   --
   --  @param Item Session that has evaluated something.
   --  @return Embedding numbers, or an empty array before any evaluation.
   function Last_State (Item : Session) return Model_Runner.Numerics.Real_Array;

   --  Run the block past the stack once: a draft of the token after Token,
   --  from the stack's state at the position before it.
   --
   --  The block is a full attention layer with its own keys and values,
   --  kept in the session beside the stack's, at the position it is told:
   --  what it attends over is what it was given at the positions before,
   --  which is why a prompt is run through it position by position after
   --  the stack has seen the prompt, and why a draft's positions are run
   --  through it again with the stack's own states once the draft is
   --  checked. Its input at a position is a projection of the next
   --  token's embedding beside the state, each normalized; its answer is
   --  a distribution over the token after that and the state it would
   --  hand to itself for one more draft.
   --
   --  @param Item Open session on a model with a block past its stack.
   --  @param Source Model it was opened on.
   --  @param Token The token at Position + 1, whose successor is drafted.
   --  @param State The stack's final state at Position, Embedding numbers
   --    -- Last_State, or a row of Evaluate_Batch's States, or what this
   --    handed back the time before for a draft chained on a draft.
   --  @param Position Which position of the block's cache this writes and
   --    attends up to; at most the session's committed count.
   --  @param Logits Distribution over the token after Token; or empty,
   --    for a position run through only to put the block's cache and
   --    state right, which skips the head.
   --  @param Next_State What the block made, Embedding numbers, for the
   --    next draft's State.
   --  @param Status Success, Lifecycle_Invalid_State where the session
   --    cannot draft, Tensor_Shape_Mismatch on a wrong width or position.
   procedure Draft_Next
     (Item       : in out Session;
      Source     : Model'Class;
      Token      : Model_Runner.Tokenizer.Token_Id;
      State      : Model_Runner.Numerics.Real_Array;
      Position   : Natural;
      Logits     : out Model_Runner.Numerics.Real_Array;
      Next_State : out Model_Runner.Numerics.Real_Array;
      Status     : out Model_Runner.Errors.Error_Info);

   --  Run the block past the stack over several positions at once, for
   --  its cache only: what Draft_Next does with no distribution asked for,
   --  position First + I taking Tokens (Tokens'First + I) beside row I of
   --  States, every product over all of them together. A prompt fed to
   --  the block a position at a time read each of its matrices once a
   --  position -- ThinkingCap's hundred-token prompt half a second more
   --  drafted than not.
   --
   --  @param Item Open session on a model with a block past its stack.
   --  @param Source Model it was opened on.
   --  @param Tokens The token at each position's successor.
   --  @param States The stack's final state at each position, Embedding
   --    numbers a row, a row a token.
   --  @param First The first position written.
   --  @param Status Success, or what Draft_Next would say.
   procedure Feed_Next
     (Item   : in out Session;
      Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array;
      States : Model_Runner.Numerics.Real_Array;
      First  : Natural;
      Status : out Model_Runner.Errors.Error_Info);

   --  Invalidate the cache and the history without releasing memory.
   --
   --  @param Item Session to reset.
   procedure Reset (Item : in out Session);

private

   --  Physical Inkling tensors. Scalar tables stay in mapped storage;
   --  projections use the same backend products as the other architectures.
   type Inkling_Weight_Role is
     (Inkling_Attention_Norm, Inkling_Query, Inkling_Key, Inkling_Value,
      Inkling_Attention_Out, Inkling_Attention_Gate, Inkling_Query_Clip,
      Inkling_Sink, Inkling_Relative, Inkling_Relative_Bias, Inkling_Relative_Clip,
      Inkling_Key_Conv, Inkling_Value_Conv, Inkling_Attention_Conv, Inkling_Feed_Conv,
      Inkling_Query_Norm, Inkling_Key_Norm, Inkling_Value_Norm,
      Inkling_Key_Dynamic, Inkling_Value_Dynamic, Inkling_Attention_Depth,
      Inkling_Feed_Depth, Inkling_Feed_Norm, Inkling_Router, Inkling_Selection_Bias,
      Inkling_Fused_Experts, Inkling_Down_Experts, Inkling_Message_Query,
      Inkling_Q_Down, Inkling_Q_Gain, Inkling_Q_Forget,
      Inkling_K_Down, Inkling_K_Gain, Inkling_K_Forget,
      Inkling_V_Down, Inkling_V_Gain, Inkling_V_Forget,
      Inkling_FFN_Down, Inkling_FFN_Gain, Inkling_FFN_Forget);
   type Inkling_Weight_Views is array (Inkling_Weight_Role) of aliased Model_Runner.Tensors.View;

   --  Qwen4's matrices a layer, read through the products, and the
   --  vectors and small tables it reads whole, decoded at load. A role a
   --  layer has not got is left empty (null).
   type Qwen4_Weight_Role is
     (Qwen4_Attention_Down, Qwen4_Attention_Up, Qwen4_Feed_Down, Qwen4_Feed_Up,
      Qwen4_Mixed, Qwen4_Beta_Alpha, Qwen4_Linear_Out,
      Qwen4_Query, Qwen4_Key, Qwen4_Value, Qwen4_Attention_Out,
      Qwen4_Index_Query, Qwen4_Index_Key,
      Qwen4_Hash_Key, Qwen4_Hash_Value,
      --  The prediction block's own (nextn): the projection of the
      --  embedding beside a stream into the stream, and its head's mixer.
      Qwen4_Next_Projection, Qwen4_Next_Head_Down, Qwen4_Next_Head_Up);
   type Qwen4_Weight_Views is array (Qwen4_Weight_Role) of aliased Model_Runner.Tensors.View;
   type Qwen4_Vector_Role is
     (Qwen4_Attention_Norm, Qwen4_Feed_Norm,
      Qwen4_Conv, Qwen4_Decay, Qwen4_Step_Bias, Qwen4_State_Norm,
      Qwen4_Query_Norm, Qwen4_Key_Norm, Qwen4_Index_Query_Norm, Qwen4_Index_Key_Norm,
      Qwen4_Hash_Key_Norm, Qwen4_Hash_Query_Norm, Qwen4_Hash_Conv_Norm, Qwen4_Hash_Conv,
      Qwen4_Next_Embedding_Norm, Qwen4_Next_State_Norm, Qwen4_Next_Head_Norm,
      --  A linear layer's tables as the device's steps take them: the
      --  convolution's taps a tap at a time (the oldest first), and the
      --  rule's numbers (A, dt's bias, the gain) one after another. Made
      --  at load, so that the device knows each by where it lies for as
      --  long as the model does. And the hash embedding's pack: the key's,
      --  the query's and the convolution's gains, then the taps, a
      --  channel's taps together.
      Qwen4_Device_Taps, Qwen4_Device_Numbers, Qwen4_Device_Hash);
   type Qwen4_Vector_Set is array (Qwen4_Vector_Role) of Model_Runner.Tensors.Real_Array_Access;

   --  What a Qwen4 session keeps between positions, and the rows one
   --  position works in: the linear layers' convolution memories and
   --  states, the hash embedding's convolution memory, the full attention
   --  layers' keys and values in binary32, the lightning indexer's raw
   --  key a position and pooled key a complete pool (each layer's, as
   --  llama.cpp's cache rounds them), a position's pool scores, and
   --  scratch. The states (Q4_Conv .. Q4_Hash_Conv) are what a rewind to
   --  the front clears; the caches are written before they are read.
   --  The rooms from Q4_Streams on are a batch's: as many positions'
   --  rows as Rows says, a position's row after the one before.
   --
   --  A check round -- a batch of two to Qwen4_Round_Most positions --
   --  leaves what a rewind into it needs (Rewind): the delta rule's
   --  states are two slots, the round reading one and leaving its last
   --  position's in the other, and a record a position before that
   --  (Delta_Rule.Chunk's Noted) past both; the convolutions' memories
   --  as they were and the round's inputs to them (Q4_Round_Conv,
   --  Q4_Round_Hash). Q4_Last is the last position's streams, the state
   --  the prediction block takes in.
   type Qwen4_Room is
     (Q4_Conv, Q4_Delta, Q4_Hash_Conv, Q4_Keys, Q4_Values, Q4_Index_Keys, Q4_Index_Pools, Q4_Index_Scores,
      Q4_Round_Conv, Q4_Round_Hash, Q4_Last,
      Q4_Streams, Q4_Next_In, Q4_Normed, Q4_Gate, Q4_Down_Out, Q4_Low, Q4_Inject, Q4_Mixed, Q4_Output,
      Q4_Wide, Q4_Small, Q4_Query, Q4_Head_Gate, Q4_Blend, Q4_Key_Row, Q4_Value_Row,
      Q4_Index_Query, Q4_Index_Key,
      Q4_Hash_Row, Q4_Hash_Key, Q4_Hash_Value, Q4_Hash_Gated);
   subtype Qwen4_Kept_Room is Qwen4_Room range Q4_Conv .. Q4_Last;
   subtype Qwen4_Batch_Room is Qwen4_Room range Q4_Streams .. Q4_Hash_Gated;
   type Qwen4_Rooms is array (Qwen4_Room) of Model_Runner.Tensors.Real_Array_Access;
   --  The pools a position of a batch attends to past the dense reach,
   --  Indexer_Top_K / Pool a position, in ascending order.
   type Qwen4_Picks is array (Model_Runner.Numerics.Element_Count range <>) of Natural;
   type Qwen4_Picks_Access is access Qwen4_Picks;
   --  The most positions of a check round a rewind reaches into.
   Qwen4_Round_Most : constant := 16;
   --  The slots of the device's ring of linear states in a generation
   --  split (Qwen4_State.Split_From): each position's states go to the
   --  slot the position after it reads, so a round of up to four positions
   --  leaves every state a rewind into it can want, and going back is the
   --  position alone.
   Qwen4_Split_Ring : constant := 5;
   --  Elements in the device state layout used by both evaluation and
   --  admission.
   --  @param Settings Model geometry.
   --  @param Cells Device cache extent, including the prediction cell.
   --  @param Slots Linear-state ring slots.
   --  @return Binary32 elements in the complete device state layout.
   function Qwen4_Device_State_Room
     (Settings : Configuration; Cells : Natural; Slots : Positive;
      Host_Layers : Natural := 0) return Model_Runner.Numerics.Element_Count;
   --  Bytes kept past resident weights for a split's full session and
   --  streamed matrix copies.
   --  @param Settings Model geometry.
   --  @param Capacity Session positions; one prediction cell is added.
   --  @param Stack_Class Largest streamed expert stack in bytes.
   --  @return Bytes reserved beside resident weights.
   function Qwen4_Split_Reserve
     (Settings : Configuration; Capacity : Natural; Stack_Class : Interfaces.Unsigned_64;
      Host_Layers : Natural := 0)
      return Interfaces.Unsigned_64;
   --  Whether a Qwen4 session on the device may go in a generation split,
   --  and the fewest trunk layers one gives the device: fewer would not
   --  pay for the streams handed over. A test of the four-layer fixture
   --  lowers it (Qwen4_Testing).
   Qwen4_Split_Allowed : Boolean := True;
   Qwen4_Split_Least : Positive := 8;
   --  The batches a generation split reads a prompt in (Qwen4_Batch_Most
   --  of them), the next read through the front while the device reads
   --  the one before (Qwen4_Evaluate's Ahead); smaller only for a test's
   --  tiny model. Overlap off, one after the other.
   Qwen4_Split_Chunk : Model_Runner.Numerics.Element_Count := 512;
   Qwen4_Overlap : Boolean := True;
   --  The host's available memory a split's plan counts with in place of
   --  the host's own (Host_Memory.Available), less what it holds and plus
   --  what it gives back; nought for the host's own. A test's.
   Qwen4_Split_Available : Interfaces.Unsigned_64 := 0;
   type Qwen4_State is record
      Index_Usage : QSA_Statistics;
      Rooms : Qwen4_Rooms := [others => null];
      Picks : Qwen4_Picks_Access := null;
      Capacity : Natural := 0;
      Rows : Model_Runner.Numerics.Element_Count := 0;
      --  Which of the delta rule's two slots holds the session's states.
      Slot : Natural range 0 .. 1 := 0;
      --  The last check round: its first position and its length, nought
      --  where there is none a rewind can reach into.
      Round_Start, Round_Count : Natural := 0;
      --  A conversation's checkpoint (Mark_Checkpoint): the linear layers'
      --  delta rule states and convolution memories and the hash
      --  embedding's history as they stood at Check_At, where the next turn
      --  of a conversation picks up (Rewind); and the same where the front
      --  sessions of one kind share ends (Front_At: rules, tools), which a
      --  session that adopts another's kept prompt goes back to. Taken from
      --  the host's copy, brought home first (Qwen4_Home) where the device
      --  read the prompt. Nought for none.
      Check_At : Natural := 0;
      Check_Delta, Check_Conv, Check_History : Model_Runner.Tensors.Real_Array_Access := null;
      Front_At : Natural := 0;
      Front_Delta, Front_Conv, Front_History : Model_Runner.Tensors.Real_Array_Access := null;
      --  The device refused a trunk batch longer than the processor's own
      --  and nothing was read (Qwen4_Evaluate): the caller reads those
      --  positions again in the processor's batches and clears it.
      Batch_Declined : Boolean := False;
      --  A prompt's next batch read ahead through the front (the
      --  processor's layers of a generation split) while the device read
      --  the batch before (Qwen4_Evaluate's Ahead): its streams, where the
      --  next call takes them up (Front_Ready), and the room the device
      --  reads and writes the batch it is given in meanwhile.
      Ahead_Streams, Device_Streams : Model_Runner.Tensors.Real_Array_Access := null;
      Ahead_Ready : Boolean := False;

      --  The device's copy, where the model reads its prompts there
      --  (Qwen4_Device, Qwen4_Evaluate.Device_Layers): the device's stamp
      --  after this session's last call there (Backend.Device.Rooms_Stamp),
      --  which still standing says the copy is this session's; whether its
      --  states -- the convolutions' memories, the delta rule's, the hash
      --  embedding's history -- are this session's after Device_States_At
      --  positions, and which of the history's two slots holds them; how
      --  many positions' keys, values, raw indexer keys and pools it holds;
      --  and whether the host's own copy is behind it, from Host_From on.
      --  And the same of the prediction block's cache: the cells the device
      --  holds, and whether the host's are behind from Next_From on.
      Device_Writes, Device_Runs : Interfaces.Unsigned_64 := 0;
      Device_States : Boolean := False;
      Device_States_At : Natural := 0;
      Device_History : Natural range 0 .. 1 := 0;
      Device_Upto : Natural := 0;
      Host_Behind : Boolean := False;
      Host_From : Natural := 0;
      Next_Upto : Natural := 0;
      Next_Behind : Boolean := False;
      Next_From : Natural := 0;
      --  The cells a layer's rows have in the device's rooms: as many as
      --  the session has reached, grown as it goes, not its capacity -- a
      --  run's whole context (262,145 cells) asked for 7.8 GB of cache and
      --  index keys there, the device refused it, and the processor read
      --  every prompt beside the device's held memory. Nought for none yet.
      Device_Cells : Natural := 0;
      --  How a prompt is read there, decided at its start from the host's
      --  memory (Plan_Qwen4_Device): the position the prompt ends at
      --  (Expect_Prompt), the positions a call takes, the positions the
      --  rooms a call uses are made for -- here and on the device, made
      --  once at that length and kept -- and whether the copies read the
      --  layers' matrices through the host's cache. Planned False: none
      --  decided, the call's own length and Device_Layers' own test.
      Prompt_End : Natural := 0;
      Device_Call : Natural := 0;
      Device_Rooms : Natural := 0;
      Device_Cache : Boolean := False;
      Device_Planned : Boolean := False;
      --  A refused device call has handed this session back to the host.
      --  Its logical split boundary may still name a front read ahead,
      --  but no later call or head of this session retries the device.
      Device_Declined : Boolean := False;
      --  A generation split (Qwen4_Evaluate.Device_Layers' Plan_Split):
      --  the trunk's layers from Split_From on are the device's, their
      --  matrices and experts held there, their states kept there between
      --  calls in a ring of Qwen4_Split_Ring slots; the layers before it
      --  are the processor's, with the hash embedding. Every trunk call
      --  reads the processor's layers and hands the streams over. Nought
      --  for none; Split_Planned once decided.
      Split_From : Natural := 0;
      Split_Planned : Boolean := False;
      --  The plan found the host too short of memory for a split: its
      --  prompts are read on the processor too, not down the whole-device
      --  path, whose copies beside a host that short read 44-50 tokens a
      --  second against the processor's ~110.
      Memory_Short : Boolean := False;
   end record;
   type Qwen4_State_Access is access Qwen4_State;

   --  The device's ring slots of a session's linear states: one, or
   --  Qwen4_Split_Ring in a generation split.
   --  @param S Session state whose split determines the retained ring size.
   --  @return One slot for an unsplit session, or Qwen4_Split_Ring for a split session.
   function Qwen4_Ring_Slots (S : Qwen4_State) return Natural
   is (if S.Split_From > 0 then Qwen4_Split_Ring else 1);
   type Inkling_Decoded_Array is array (Natural range <>) of Model_Runner.Tensors.Real_Array_Access;
   type Inkling_Decoded_Access is access Inkling_Decoded_Array;
   type Inkling_Scale_Totals is array (Natural range <>) of Interfaces.Unsigned_64;
   type Inkling_Scale_Totals_Access is access Inkling_Scale_Totals;
   --  Scalar contracts shared with the independent test-crate probes.
   --  @param Value Single-precision attention exponent argument.
   --  @return  The reference-profile exponential used by scalar attention tails.
   function Reference_Attention_Exp (Value : Real) return Real;
   --  Apply reference-profile rotary encoding to the supplied draft heads.
   --  @param Values Concatenated head coordinates updated in place.
   --  @param Heads Number of concatenated heads.
   --  @param Width Even coordinate width of each head.
   --  @param Position Sequence position governing the rotation angles.
   --  @param Base Rotary frequency base from the validated model configuration.
   procedure Draft_Rotate
     (Values : in out Real_Array; Heads, Width : Element_Count; Position : Natural; Base : Wide_Real);
   --  Lane-wise reference arithmetic; tails use the scalar contract.
   --  @param Values Coordinates replaced by reference exponentials.
   --  @param Subtract Common offset subtracted before exponentiation.
   procedure Draft_Exp (Values : in out Real_Array; Subtract : Real := 0.0);
   --  Apply reference SiLU gating and multiply by the corresponding up-projection coordinates.
   --  @param Gate Gate coordinates replaced by the gated feed-forward activation.
   --  @param Up Up-projection coordinates aligned with Gate; must be at least as long.
   procedure Draft_Activate (Gate : in out Real_Array; Up : Real_Array);
   --  Execute the target-gated vector reference exponential, preserving the scalar-tail contract.
   --  @param Values Coordinates replaced by reference exponentials.
   --  @param Subtract Common offset subtracted before exponentiation.
   procedure Draft_Vector_Exp (Values : in out Real_Array; Subtract : Real := 0.0);
   pragma Machine_Attribute (Draft_Vector_Exp, "target", "avx512f,avx512bw,avx512vl,avx2,fma");
   pragma No_Inline (Draft_Vector_Exp);
   --  Execute the target-gated vector reference SiLU gate with the scalar-tail contract.
   --  @param Gate Gate coordinates replaced by the gated feed-forward activation.
   --  @param Up Aligned up-projection coordinates, at least as long as Gate.
   procedure Draft_Vector_Activate (Gate : in out Real_Array; Up : Real_Array);
   pragma Machine_Attribute (Draft_Vector_Activate, "target", "avx512f,avx512bw,avx512vl,avx2,fma");
   pragma No_Inline (Draft_Vector_Activate);
   --  Construct reusable reference-profile cosine/sine pairs for one sequence position.
   --  @param Width Positive even head width.
   --  @param Position Sequence position for the generated angles.
   --  @param Base Validated rotary frequency base.
   --  @param Table Output holding at least Width coordinates, with each cosine followed by its sine.
   procedure Draft_Rotation (Width : Element_Count; Position : Natural; Base : Wide_Real;
                             Table : out Real_Array);
   --  Apply a precomputed reference rotation table to each supplied head.
   --  @param Values Concatenated head coordinates updated in place.
   --  @param Heads Number of concatenated heads.
   --  @param Width Even coordinate width of each head.
   --  @param Table Cosine/sine pairs previously constructed for this head width and position.
   procedure Draft_Apply_Rotation (Values : in out Real_Array; Heads, Width : Element_Count;
                                   Table : Real_Array);
   --  The anchor is context, not a proposed output. Observers retain all rows.
   --  @param Item Session supplying the backend, arithmetic policy and observers.
   --  @param Weight Projection view over immutable model storage.
   --  @param Input Concatenated input vectors including the context anchor.
   --  @param Count Number of input vectors, including the anchor.
   --  @param Output Output storage for the proposal rows; observer reporting retains all input rows.
   --  @param Status Success or projection failure.
   procedure Draft_Project_Proposals
     (Item : Session; Weight : Model_Runner.Tensors.View;
      Input : Model_Runner.Tensors.Real_Array_Access; Count : Element_Count;
      Output : Model_Runner.Tensors.Real_Array_Access; Status : out Model_Runner.Errors.Error_Info);
   --  Project a draft batch and add it to the supplied residual, using the existing fallback when packing is
   --    ineligible.
   --  @param Item Session supplying backend state, cancellation and draft scratch storage.
   --  @param Weight Immutable projection matrix.
   --  @param Input Concatenated batch input vectors.
   --  @param Count Number of input vectors to project.
   --  @param Residual Batch residual updated with the projection result.
   --  @param Room Projection scratch space used by the non-packed fallback.
   --  @param Status Success or cancellation/projection failure.
   procedure Draft_Product_Add
     (Item : in out Session; Weight : Model_Runner.Tensors.View;
      Input : Model_Runner.Tensors.Real_Array_Access; Count : Element_Count;
      Residual, Room : Model_Runner.Tensors.Real_Array_Access;
      Status : out Model_Runner.Errors.Error_Info);
   --  Native DSpark GQA primitives, each preserving the existing reference fold.
   --  @param Queries Concatenated query vectors for the requested native draft heads.
   --  @param Key Key coordinates shared by the query products.
   --  @param Width Coordinate width of each query and key head.
   --  @param Many Number of supported simultaneous query products.
   --  @param Result Output containing the products in query order with the reference fold preserved.
   procedure Draft_Dots (Queries, Key : Real_Array; Width, Many : Element_Count; Result : out Real_Array);
   pragma Machine_Attribute (Draft_Dots, "target", "avx512f,avx512bw,avx512vl,avx2,fma");
   pragma No_Inline (Draft_Dots);
   --  Accumulate a shared value row into one to four strided outputs using the reference fused-product order.
   --  @param Value Nonempty value row with a coordinate count divisible by eight.
   --  @param Gains At least Many per-output probability gains.
   --  @param Into Output rows updated in place; storage must cover the final strided row.
   --  @param Stride Coordinate distance between output rows, at least Value's length.
   --  @param Many Number of output rows, from one through four.
   procedure Draft_Values (Value, Gains : Real_Array; Into : in out Real_Array;
                           Stride, Many : Element_Count);
   pragma No_Inline (Draft_Values);

   type Expert_Packed_Array is array (Natural range <>) of Model_Runner.Backend.CPU.Packed_Rows;

   --  The most experts a token may route to and still have its experts cut
   --  by rows.
   Expert_Split_Most : constant := 16;
   --  Inkling's rewind slots: zero the turn boundary, one an earlier
   --  fallback, two and three rotating, four the turn boundary zero held
   --  before, five the front a conversation's sessions share, six where
   --  the tools its helpers are offered too end (Mark_Checkpoint).
   --  Snapshots keep zero to three, five and six.
   Inkling_Kept_Slots : constant := 3;
   Inkling_Front_Slot : constant := 5;
   Inkling_Tools_Slot : constant := 6;
   type Inkling_Boundaries is array (Natural range 0 .. 6) of Natural;

   --  Shared native projection routes, qualified by the test-crate child against an independent oracle.
   --  @param Item Session supplying backend and arithmetic/observer policy.
   --  @param Weight Immutable projection view.
   --  @param Vector Input vector consumed by the projection.
   --  @param Target Output vector receiving the projection and any admitted runtime adapter contribution.
   --  @param Status Success or projection failure.
   procedure Product
     (Item : Session; Weight : Model_Runner.Tensors.View;
      Vector, Target : Model_Runner.Tensors.Real_Array_Access; Status : out Model_Runner.Errors.Error_Info);
   --  Project the active batch through the session's backend and admitted runtime adapters.
   --  @param Item Session supplying backend, cancellation and arithmetic/observer policy.
   --  @param Weight Immutable projection matrix.
   --  @param Vectors Concatenated input vectors; only Count times Weight.Columns coordinates are observed.
   --  @param Count Number of input vectors to project.
   --  @param Target Output storage for Count times Weight.Rows coordinates.
   --  @param Status Success or projection/adapter failure.
   procedure Product_Batch
     (Item : Session; Weight : Model_Runner.Tensors.View; Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count : Element_Count; Target : Model_Runner.Tensors.Real_Array_Access;
      Status : out Model_Runner.Errors.Error_Info);

   --  Add the model's admitted runtime adapter contributions to an existing batch projection.
   --  @param Item Owning session and prepared model with admitted adapter attachments.
   --  @param Weight Base projection identifying the matching admitted adapter tensor pairs.
   --  @param Input Concatenated original input vectors.
   --  @param Count Number of vectors in Input and Into.
   --  @param Into Existing output vectors updated by adapter contributions.
   --  @param Status Success or adapter shape/arithmetic failure.
   procedure Apply_Adapters_Batch
     (Item : Session; Weight : Model_Runner.Tensors.View; Input : Model_Runner.Numerics.Real_Array;
      Count : Model_Runner.Numerics.Element_Count; Into : in out Model_Runner.Numerics.Real_Array;
      Status : out Model_Runner.Errors.Error_Info);

   --  How many positions a layer holds, and where its rows begin. One
   --  entry a layer; see the Session's own comment for what they mean.
   type Cell_Counts is
     array (Natural range <>) of Model_Runner.Numerics.Element_Count;
   type Cell_Counts_Access is access Cell_Counts;

   --  One expert's feed-forward block. The three matrices are views into the
   --  stacked tensor the file carries -- the expert axis is the outermost, so
   --  an expert's rows are contiguous and a view over them needs no copy.
   type Expert is record
      Gate : aliased Model_Runner.Tensors.View;
      Up   : aliased Model_Runner.Tensors.View;
      Down : aliased Model_Runner.Tensors.View;
   end record;

   type Expert_Array is array (Natural range <>) of Expert;
   type Expert_Array_Access is access Expert_Array;

   type Layer is record
      Inkling_Weights : Inkling_Weight_Views;
      Qwen4_Weights : Qwen4_Weight_Views;
      Qwen4_Vectors : Qwen4_Vector_Set := [others => null];
      --  Stable index in the model's layer array, used to keep equally
      --  numbered experts in different layers distinct.
      Number : Natural := 0;

      Attention_Norm : Model_Runner.Tensors.Real_Array_Access;

      --  Whether this dense layer's feed-forward is the processor's where
      --  the device runs the rest: a dense model the device's room does
      --  not take whole, split as a mixture's experts are, its top layers'
      --  gate, up and down left on the host in panels.
      Host_Feed : Boolean := False;

      --  Whether this layer's expert stacks are held on the device and the
      --  layer goes whole there, in a mixture split between the two: the
      --  room beside the context holds some layers' stacks and not every
      --  layer's, and those it holds run whole rather than split. Every
      --  layer of a mixture held whole (Model.Stacked) leaves this false.
      Mixture_Held : Boolean := False;

      --  And those three as the file holds them, which the panels replace
      --  in Gate, Up and Down: what the device uploads to run the layer
      --  whole over a batch long enough to repay it (Stream_Least).
      File_Gate, File_Up, File_Down : Model_Runner.Tensors.View;

      --  A layer the device holds whole until the cache wants its room:
      --  its feed-forward's panels, built at load as a split's are, kept
      --  here while Gate, Up and Down are the file's and the device runs
      --  them. Moved to the processor (Room_For_Cache), the panels go into
      --  Gate, Up and Down and the file's into File_*, as a split layer
      --  has them from the start. Absent for every other layer.
      Panel_Gate, Panel_Up, Panel_Down : Model_Runner.Tensors.View;

      --  Applied to what a sublayer produced, before it is added back to
      --  the residual, rather than to what it was given. Null for an
      --  architecture that normalizes only on the way in, which is every
      --  one here but Gemma2.
      Post_Attention_Norm : Model_Runner.Tensors.Real_Array_Access;
      Post_Feed_Norm      : Model_Runner.Tensors.Real_Array_Access;

      --  The shift beside each of those gains, for the architecture whose
      --  normalization centres as well as scaling. Null for Gemma2 and
      --  Gemma3, whose post-normalizations are by root mean square and
      --  carry no bias, and null for every architecture that has no post-
      --  normalization at all.
      Post_Attention_Norm_Bias : Model_Runner.Tensors.Real_Array_Access;
      Post_Feed_Norm_Bias      : Model_Runner.Tensors.Real_Array_Access;

      --  Each centred normalization's gain and shift laid end to end,
      --  twice the width, which is how the device's normalizing step
      --  takes the two: one resident weight. Built as the block resolves,
      --  for a normalization the engine centres; null for one it scales
      --  by root mean square, and for one the layer has not got.
      Attention_Norm_Pair      : Model_Runner.Tensors.Real_Array_Access;
      Feed_Norm_Pair           : Model_Runner.Tensors.Real_Array_Access;
      Post_Attention_Norm_Pair : Model_Runner.Tensors.Real_Array_Access;
      Post_Feed_Norm_Pair      : Model_Runner.Tensors.Real_Array_Access;

      --  The bias its normalization carries, for an architecture that
      --  centres rather than scaling. Null for every architecture that
      --  normalizes by root mean square, which is all of them but Falcon
      --  and Phi2.
      Attention_Norm_Bias : Model_Runner.Tensors.Real_Array_Access;
      Query : aliased Model_Runner.Tensors.View;
      Key : aliased Model_Runner.Tensors.View;
      Value : aliased Model_Runner.Tensors.View;

      --  DeepSeek's latent attention projections. The query goes through
      --  Q_A to a latent, normalized by Q_A_Norm, then Q_B out to the
      --  heads -- or straight through Query where the file states no query
      --  latent, as the lite models do. The keys and values go through
      --  KV_A_MQA to a latent beside the rotated slice they share, the
      --  latent normalized by KV_A_Norm, then KV_B out to a nope key and a
      --  value a head. Null for every architecture but DeepSeek.
      Q_A       : aliased Model_Runner.Tensors.View;
      Q_B       : aliased Model_Runner.Tensors.View;
      KV_A_MQA  : aliased Model_Runner.Tensors.View;

      --  Its two row ranges, the latent's and the rotated slice's, as views
      --  of their own for the device's whole layer, which projects them
      --  apart; the host reads KV_A_MQA whole.
      KV_A_Lat  : aliased Model_Runner.Tensors.View;
      KV_A_Rope : aliased Model_Runner.Tensors.View;
      KV_B      : aliased Model_Runner.Tensors.View;

      --  The bytes KV_B views where the file splits it in two -- the keys'
      --  part transposed, as attn_k_b, and the values', as attn_v_b, which
      --  the current converter writes -- put back together as one matrix
      --  here at load. Null where KV_B views the file's own attn_kv_b.
      KV_B_Built : Model_Runner.Bytes.Byte_Array_Access := null;

      --  KV_B decoded whole, a row a head's key or value dimension and
      --  the width of the latent, where the attention is absorbed: each
      --  head's key rows folded into its query and its value rows taking
      --  its blend back out, a column at a time. Null otherwise.
      KV_B_Dense : Model_Runner.Tensors.Real_Array_Access := null;

      --  And each head's key rows turned on their side, for the device to
      --  fold a head's query through as a product of its own: a row a latent
      --  dimension, a column a key dimension, a head's after another, in
      --  half precision. Absent where the attention is not absorbed.
      KV_B_Absorb       : aliased Model_Runner.Tensors.View;
      KV_B_Absorb_Bytes : Model_Runner.Bytes.Byte_Array_Access := null;
      Q_A_Norm  : Model_Runner.Tensors.Real_Array_Access;
      KV_A_Norm : Model_Runner.Tensors.Real_Array_Access;

      --  Added to the projections after they are computed. Null for an
      --  architecture that has none, which is what Llama has.
      Query_Bias     : Model_Runner.Tensors.Real_Array_Access;
      Key_Bias       : Model_Runner.Tensors.Real_Array_Access;
      Value_Bias     : Model_Runner.Tensors.Real_Array_Access;

      --  Key_Bias and then Value_Bias in one array, which the device's
      --  step that readies the heads reads both from; null where either
      --  is.
      KV_Bias        : Model_Runner.Tensors.Real_Array_Access;
      --  A gain for each element of a head, applied to every query head and
      --  every key head before the rotation. Null for an architecture that
      --  does not normalize its heads, which is what Llama and Qwen2 are.
      Query_Norm     : Model_Runner.Tensors.Real_Array_Access;
      Key_Norm       : Model_Runner.Tensors.Real_Array_Access;

      --  LFM3's gate a head: a row of the embedding's width for each query
      --  head, whose product with the layer's normalized input, through the
      --  logistic function, scales that head's blend. Read whole, a few
      --  thousand numbers a head. Null for every other architecture.
      Head_Gate      : Model_Runner.Tensors.Real_Array_Access;

      --  Command-R+ normalizes each query head and each key head too, but
      --  centred rather than by the root mean square and with a gain for
      --  every head rather than one shared across them. Null for Command-R
      --  itself, which carries none, and for every other architecture.
      Query_Head_Norm : Model_Runner.Tensors.Real_Array_Access;
      Key_Head_Norm   : Model_Runner.Tensors.Real_Array_Access;

      --  What the code variant of jina-bert-v2 carries and the text one
      --  does not: a centred normalization over the whole of the queries
      --  and another over the whole of the keys, after their biases and
      --  before the heads are cut -- the width of the projection, not of
      --  a head, which is what tells them from the two above -- and a
      --  third normalization of the attention sublayer, taken over the
      --  normalized sum with the layer's input added to it once more.
      --  Six tensors, all six or none: a file with some of them is a
      --  model this does not compute. Null for every other architecture.
      Query_Whole_Norm      : Model_Runner.Tensors.Real_Array_Access;
      Query_Whole_Norm_Bias : Model_Runner.Tensors.Real_Array_Access;
      Key_Whole_Norm        : Model_Runner.Tensors.Real_Array_Access;
      Key_Whole_Norm_Bias   : Model_Runner.Tensors.Real_Array_Access;
      Second_Attention_Norm      : Model_Runner.Tensors.Real_Array_Access;
      Second_Attention_Norm_Bias : Model_Runner.Tensors.Real_Array_Access;
      Attention_Out : aliased Model_Runner.Tensors.View;

      --  Added to what a projection produced, for an architecture that
      --  biases every projection rather than only the three that make the
      --  queries, keys and values. Null everywhere but Phi2, which is the
      --  first architecture here to carry one on the way out of attention
      --  and on both sides of the feed-forward.
      Out_Bias       : Model_Runner.Tensors.Real_Array_Access;
      Up_Bias        : Model_Runner.Tensors.Real_Array_Access;
      Down_Bias      : Model_Runner.Tensors.Real_Array_Access;
      Feed_Norm      : Model_Runner.Tensors.Real_Array_Access;

      --  The shift beside that gain, for the architectures whose
      --  normalization is a centred one. Null everywhere else, and null for
      --  a centred architecture whose two sublayers run in parallel, which
      --  has no separate feed normalization to bias.
      Feed_Norm_Bias : Model_Runner.Tensors.Real_Array_Access;
      Gate : aliased Model_Runner.Tensors.View;
      Up : aliased Model_Runner.Tensors.View;
      Down : aliased Model_Runner.Tensors.View;

      --  What a mixture-of-experts layer carries instead: the router, which
      --  scores every expert for a position, and the experts themselves.
      --  Both are absent from a dense layer, where Gate, Up and Down are the
      --  whole feed-forward block.
      Router  : aliased Model_Runner.Tensors.View;

      --  What the router adds before it chooses, where an architecture
      --  states one.
      Router_Bias : Model_Runner.Tensors.Real_Array_Access;

      --  What is added to the gate's scores to choose the experts and not
      --  to weight them: DeepSeek-V3's exp_probs_b, which a sigmoid-gated
      --  mixture carries to keep its experts evenly loaded. The chosen few
      --  are weighted by their own scores as the gate left them. Null for
      --  every mixture that states none.
      Select_Bias : Model_Runner.Tensors.Real_Array_Access;

      --  The experts' biases, held whole rather than a slice an expert.
      --  One expert's are the run of Expert_Feed at its own index, which
      --  the mixture below reaches by arithmetic -- there is nothing to
      --  gain by copying thirty-two runs out of three arrays and a
      --  megabyte to lose.
      Expert_Gate_Bias : Model_Runner.Tensors.Real_Array_Access;
      Expert_Up_Bias   : Model_Runner.Tensors.Real_Array_Access;
      Expert_Down_Bias : Model_Runner.Tensors.Real_Array_Access;

      --  One learned score a head, which joins the softmax's denominator
      --  and has no value behind it.
      --
      --  A head with a sink can attend to nothing: the sink competes with
      --  every real score for the weight, so when none of them is large the
      --  weights all come out small rather than being forced to sum to one
      --  over whatever is there. It costs one exponential a head and it is
      --  the only thing in this file that adds to a denominator without
      --  adding to a numerator.
      Sinks : Model_Runner.Tensors.Real_Array_Access;
      Experts : Expert_Array_Access := null;

      --  The experts' three matrices as the file stores them: one stack
      --  each, the expert axis outermost, of which every entry of Experts
      --  is a slice. A device that holds the whole model keeps each stack
      --  as one matrix and reads a token's chosen experts out of it in one
      --  dispatch, which is what Model.Stacked says it does.
      Gate_Stack : Model_Runner.Tensors.View;
      Up_Stack   : Model_Runner.Tensors.View;
      Down_Stack : Model_Runner.Tensors.View;

      --  A linear attention layer's own tensors, null and absent for a
      --  layer that attends in full. Mix projects the queries, keys and
      --  values at once; Z_Gate the gate the normalized blend is scaled
      --  by; Alpha and Beta the decay and the update rate, one number a
      --  value head; A_Log and DT_Bias shape the decay; Conv the
      --  convolution's taps, Conv_Kernel of them for every component of
      --  the mix; State_Norm the gain of the blend's normalization, one
      --  a component of a head; Linear_Out the projection back.
      Mix        : aliased Model_Runner.Tensors.View;
      Z_Gate     : aliased Model_Runner.Tensors.View;
      Alpha      : aliased Model_Runner.Tensors.View;
      Beta       : aliased Model_Runner.Tensors.View;
      A_Log      : Model_Runner.Tensors.Real_Array_Access;
      DT_Bias    : Model_Runner.Tensors.Real_Array_Access;
      Conv       : Model_Runner.Tensors.Real_Array_Access;
      State_Norm : Model_Runner.Tensors.Real_Array_Access;
      Linear_Out : aliased Model_Runner.Tensors.View;

      --  Mamba's projections and the vectors its scan reads. Ssm_In splits
      --  the input into the inner activation and its gate; Ssm_X projects
      --  the inner activation to the time step, B and C; Ssm_Dt projects the
      --  time step up to the inner width; Ssm_A is the state transition, one
      --  a state a channel and already the negative exponential the file
      --  stores; Ssm_D the skip a channel; Conv_Bias the convolution's bias.
      --  Conv, DT_Bias and Linear_Out above hold the convolution's taps, the
      --  time step's bias and the projection back, whose names Mamba shares
      --  with the gated delta rule. Null for every other architecture.
      Ssm_In     : aliased Model_Runner.Tensors.View;
      Ssm_X      : aliased Model_Runner.Tensors.View;
      Ssm_Dt     : aliased Model_Runner.Tensors.View;
      Ssm_A      : Model_Runner.Tensors.Real_Array_Access;
      Ssm_D      : Model_Runner.Tensors.Real_Array_Access;
      Conv_Bias  : Model_Runner.Tensors.Real_Array_Access;

      --  Jamba normalizes the time step and the B and C its scan reads --
      --  each the slice the ssm_x projection produced -- before the scan,
      --  by root mean square with a gain of its own. Null for plain Mamba,
      --  which does not.
      Ssm_Dt_Norm : Model_Runner.Tensors.Real_Array_Access;
      Ssm_B_Norm  : Model_Runner.Tensors.Real_Array_Access;
      Ssm_C_Norm  : Model_Runner.Tensors.Real_Array_Access;

      --  A_Log, DT_Bias and State_Norm laid end to end, which is how the
      --  device's rule step takes the three: one resident weight. Built
      --  as the block resolves, for a linear layer; null otherwise.
      Linear_Numbers : Model_Runner.Tensors.Real_Array_Access;

      --  RWKV6's block. Its time mix -- the attention it has instead -- and
      --  its channel mix -- the feed-forward it has instead. The five
      --  projections a token is mixed through (receptance, key, value, the
      --  gate and the way out), and the channel mix's three; all read
      --  through the product and repacked like any other matrix. Beside
      --  them the vectors the product does not touch: the shift's own
      --  interpolation (Rwkv_Lerp_X) and its data-dependent part's two low
      --  projections (Rwkv_TM_W1/W2), the decay's bias (Rwkv_Decay) and its
      --  two (Rwkv_Decay_W1/W2), the first token's bonus (Rwkv_First), the
      --  per-head normalization on the mixed state (Rwkv_TM_LN and its
      --  shift), the five streams' interpolation laid end to end
      --  (Rwkv_Lerp_Fused), and the channel mix's two shifts. ln1 and ln2
      --  are Attention_Norm and Second_Attention_Norm with their shifts,
      --  and ln0 the model's Embedding_Norm, all read where they belong.
      Rwkv_R        : aliased Model_Runner.Tensors.View;
      Rwkv_K        : aliased Model_Runner.Tensors.View;
      Rwkv_V        : aliased Model_Runner.Tensors.View;
      Rwkv_G        : aliased Model_Runner.Tensors.View;
      Rwkv_TM_Out   : aliased Model_Runner.Tensors.View;
      Rwkv_CM_K     : aliased Model_Runner.Tensors.View;
      Rwkv_CM_V     : aliased Model_Runner.Tensors.View;
      Rwkv_CM_R     : aliased Model_Runner.Tensors.View;

      Rwkv_Lerp_X     : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_Lerp_Fused : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_TM_W1      : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_TM_W2      : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_First      : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_Decay      : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_Decay_W1   : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_Decay_W2   : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_TM_LN      : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_TM_LN_Bias : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_CM_Lerp_K  : Model_Runner.Tensors.Real_Array_Access;
      Rwkv_CM_Lerp_R  : Model_Runner.Tensors.Real_Array_Access;

      --  The block's small tables laid end to end for the device, which
      --  keeps them as one resident weight: see Pair_Norms.
      Rwkv_Pack       : Model_Runner.Tensors.Real_Array_Access;

      --  A Mamba2 mixer's small tables laid end to end for the device:
      --  see Pair_Norms.
      Ssm_Pack        : Model_Runner.Tensors.Real_Array_Access;

      --  The expert every position of a mixture goes through as well,
      --  with the row that gates it; absent where the mixture has none.
      Shared_Gate   : aliased Model_Runner.Tensors.View;
      Shared_Up     : aliased Model_Runner.Tensors.View;
      Shared_Down   : aliased Model_Runner.Tensors.View;
      Shared_Router : Model_Runner.Tensors.Real_Array_Access;

      --  And the block past the stack's: what turns the stack's last
      --  state and the next token's embedding into this block's input,
      --  with the two normalizations before the projection and the one
      --  after the block, ahead of the shared output head.
      Next_Proj  : aliased Model_Runner.Tensors.View;
      Next_ENorm : Model_Runner.Tensors.Real_Array_Access;
      Next_HNorm : Model_Runner.Tensors.Real_Array_Access;
      Next_Head_Norm : Model_Runner.Tensors.Real_Array_Access;

      --  Gemma4's per-layer input: the gate that takes the layer's output
      --  down to Layer_Input numbers, which the layer's own row of the
      --  embedding a layer then scales, the projection back up and the
      --  normalization after it, added to the residual. Absent where the
      --  model has no embedding a layer.
      Input_Gate      : aliased Model_Runner.Tensors.View;
      Input_Proj      : aliased Model_Runner.Tensors.View;
      Input_Post_Norm : Model_Runner.Tensors.Real_Array_Access;

      --  The one number Gemma4 multiplies the whole residual by at the
      --  layer's end, where the file carries it; null otherwise.
      Output_Scale    : Model_Runner.Tensors.Real_Array_Access;

      --  For the device: that scale a row of the model's width, and the
      --  values' gain a head of ones where the layer keeps its own cache.
      --  Null otherwise.
      Scale_Row       : Model_Runner.Tensors.Real_Array_Access;
      Value_Gain      : Model_Runner.Tensors.Real_Array_Access;

      --  Gemma4's mixture beside its dense feed-forward: the dense one's
      --  answer normalized by Post_Feed_Norm_1, the experts' input by
      --  Pre_Feed_Norm_2 and their sum by Post_Feed_Norm_2, the two
      --  added and normalized by Post_Feed_Norm. An expert's answer is
      --  multiplied by its own Expert_Down_Scale. The router reads the
      --  experts' input, its columns folded at load by what makes that
      --  input the router's own (Fold_Router). Null for every other
      --  architecture.
      Pre_Feed_Norm_2   : Model_Runner.Tensors.Real_Array_Access;
      Post_Feed_Norm_1  : Model_Runner.Tensors.Real_Array_Access;
      Post_Feed_Norm_2  : Model_Runner.Tensors.Real_Array_Access;
      Expert_Down_Scale : Model_Runner.Tensors.Real_Array_Access;

      --  The router's folded columns, in binary32, that Router views.
      Router_Folded     : Model_Runner.Bytes.Byte_Array_Access := null;

      --  Gemma4's experts' gate and up as the file keeps them, one stack
      --  of each expert's gate rows then its up rows, for the device's
      --  whole layer; and each expert's scale a row of the model's width,
      --  as the device multiplies its answer by. Empty and null otherwise.
      Fused_Stack       : Model_Runner.Tensors.View;
      Expert_Scale_Rows : Model_Runner.Tensors.Real_Array_Access := null;
   end record;

   --  Original storage slices for one expert, with the prepared per-expert
   --  role and activation contract retained independently of CPU panels.
   --  @param Current Prepared layer retaining original expert storage views.
   --  @param Which Expert index within the layer.
   --  @param Feed Feed-forward width of the selected expert.
   --  @param Width Embedding width of the expert's input and output.
   --  @param Gate Output view of the expert's gate rows with its prepared role and activation contract.
   --  @param Up Output view of the expert's up-projection rows.
   --  @param Down Output view of the expert's down-projection rows.
   --  @param Status Success or invalid expert/storage shape.
   procedure Device_Expert_Views
     (Current : Layer; Which : Natural; Feed, Width : Element_Count;
      Gate, Up, Down : out Model_Runner.Tensors.View;
      Status : out Model_Runner.Errors.Error_Info);

   type Layer_Array is array (Natural range <>) of Layer;

   --  Room for the block past the stack's re-encoded matrices.
   type Light_Bytes is array (1 .. 32) of Model_Runner.Bytes.Byte_Array_Access;
   type Light_List is
     array (Positive range <>) of Model_Runner.Bytes.Byte_Array_Access;
   type Light_List_Access is access Light_List;
   type Layer_Array_Access is access Layer_Array;

   --  A matrix's name against where its bytes begin, for a watcher to ask
   --  which matrix a product is about to read.
   --  A stack of experts says how many it holds and how long one is, so
   --  that a product reading one expert's slice can be told as that
   --  expert's.
   type Named_View is record
      Base    : System.Address := System.Null_Address;
      Offset  : Model_Runner.Bytes.Byte_Count := 0;
      Name    : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Experts : Natural := 0;
      Slice   : Model_Runner.Bytes.Byte_Count := 0;
   end record;

   type Named_View_List is array (Positive range <>) of Named_View;
   type Named_View_Access is access Named_View_List;

   --  A mapped panel cache, held for as long as the model reads it.
   type Panel_Map_Access is access Model_Runner.Byte_Sources.Files.File_Source;

   --  The copy of fresh panels to the cache, while it runs.
   type Panel_Writing_Access is access Model_Runner.Panel_Cache.Writing;

   --  See Model.Samples.
   type Sample_Holder is record
      Taken : Boolean := False;
      Count : Model_Runner.Bytes.Byte_Count := 0;
      Bytes : Model_Runner.Bytes.Byte_Array (1 .. 4_097) := [others => 0];
   end record;
   type Sample_Access is access Sample_Holder;

   type Runtime_Pair is record
      Target : Model_Runner.Tensors.View;
      Down, Up : Model_Runner.Tensors.Real_Array_Access := null;
      Rank : Model_Runner.Numerics.Element_Count := 0;
      Factor : Model_Runner.Numerics.Wide_Real := 0.0;
      Down_Index, Up_Index : Positive := 1;
   end record;
   type Runtime_Pair_List is array (Positive range <>) of Runtime_Pair;
   type Runtime_Pair_Access is access Runtime_Pair_List;
   Runtime_Tile : constant Model_Runner.Numerics.Element_Count := 8;

   type DSpark_Layer is record
      Mix, Norm, Key_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Key, Value : Model_Runner.Tensors.View;
   end record;
   type DSpark_Layers is array (Natural range 0 .. 2) of DSpark_Layer;
   type DSpark_Weights is record
      Contexts : DSpark_Layers;
      Mask, Markov_W1, Markov_W2, Joint : Model_Runner.Tensors.View;
      Context_Mix, Context_Norm, Markov_Bias, Joint_Bias :
        Model_Runner.Tensors.Real_Array_Access := null;
   end record;
   type DSpark_Weights_Access is access DSpark_Weights;

   --  One mapped file of a model in several: where its bytes begin in the
   --  joined span the container's offsets count in, how many there are,
   --  and where the mapping puts the first of them.
   type Weight_Part is record
      Start  : Model_Runner.Bytes.Byte_Count := 0;
      Length : Model_Runner.Bytes.Byte_Count := 0;
      Base   : System.Address := System.Null_Address;
   end record;
   --  As many as a shard set holds (GGUF.Shards.Max_Shards).
   Weight_Parts_Most : constant := 64;
   type Weight_Part_List is array (1 .. Weight_Parts_Most) of Weight_Part;

   type Model is limited new Ada.Finalization.Limited_Controlled with record
      Ready       : Boolean := False;
      Sessions    : Natural := 0;
      Borrowers   : Natural := 0;
      DSpark_Target : access Model'Class := null;
      DSpark_Views : DSpark_Weights_Access := null;
      Settings    : Configuration;
      --  The model's weights, and where in the file they begin.
      --
      --  Arena is the copy, and is null when there is none: a source that
      --  can say where its bytes already are is read where they lie, which
      --  for a mapped file means the weights are the file's own pages --
      --  never copied, never counted as this program's memory, and faulted
      --  in as they are touched rather than all at once. Weights_Base and
      --  Weights_Span describe whichever of the two it turned out to be, and
      --  everything downstream reads only those.
      Arena       : Model_Runner.Bytes.Byte_Array_Access := null;
      Arena_Base  : Model_Runner.Bytes.Byte_Count := 0;
      Weights_Base : System.Address := System.Null_Address;
      Weights_Span : Model_Runner.Bytes.Byte_Count := 0;
      Weights_Held : Boolean := False;

      --  Or, for a model in several files each mapped where it lies, every
      --  file's mapping: a tensor is a view into the file that holds it
      --  (Resolve), and Weights_Base and Weights_Span describe the first
      --  file's tensors alone. No parts where the weights are one span.
      Weight_Parts : Weight_Part_List := [others => (others => <>)];
      Weight_Part_Count : Natural := 0;

      --  The bytes Fingerprint samples across the weights, read once a
      --  load; see there. A holder rather than fields, because the
      --  fingerprint is asked of a model it may not change.
      Samples     : Sample_Access := new Sample_Holder;

      --  The decoded copy of the weight matrices, when one was asked for.
      --  Every matrix view then refers into this instead of into the file's
      --  own bytes, and the file's arena stays mapped for whatever was not
      --  repacked.
      Repacked    : Model_Runner.Bytes.Byte_Array_Access := null;

      --  Or the same panels mapped from the cache a load before wrote, when
      --  they were found there; null otherwise.
      Panel_Map   : Panel_Map_Access := null;

      --  The copy of fresh panels to the cache, while it runs.
      Panel_Writer : Panel_Writing_Access := null;

      --  How long writing it took.
      Repack_Ns   : Model_Runner.Clocks.Nanoseconds := 0;

      --  The output head at four bits, for a model that only drafts.
      Light_Head  : Model_Runner.Bytes.Byte_Array_Access := null;

      --  The output head as the file stores it, kept where the head was
      --  written in panels: the four-bit heads are encoded from the file's
      --  own rows, not from rows put back together out of panels one at a
      --  time.
      Output_As_Stored : Model_Runner.Tensors.View;

      --  The rows of the head a draft from the block past the stack reads,
      --  at four bits, where the run asked for them; empty otherwise.
      Draft_Head       : aliased Model_Runner.Tensors.View;
      Draft_Head_Bytes : Model_Runner.Bytes.Byte_Array_Access := null;

      --  The block past the stack's matrices at four bits, where the run
      --  asked for them; see Lighten_Next_Block.
      Next_Light : Light_Bytes := [others => null];

      --  The stack's eight-bit matrices at five bits, for a model that
      --  only drafts; see Lighten_Layers.
      Layers_Light : Light_List_Access := null;

      --  What every resolved matrix is called, against where it lives.
      --
      --  A view carries an address and a length and no name, which is right
      --  -- a name is a fact about a file and a view is a fact about memory
      --  -- and it leaves nothing to tell a watcher which matrix it is
      --  looking at. Resolve knows both at once and writes the pair down
      --  here, and that is the only place the two ever meet.
      --
      --  Read only by a run that is watching, and a linear walk when it is:
      --  two hundred comparisons against a product of a million multiplies.
      Named       : Named_View_Access := null;
      Named_Up    : Natural := 0;

      Layers      : Layer_Array_Access := null;

      --  The blocks past the stack, Next_Layers of them, which the stack
      --  never runs: a draft of the token after the next, when asked.
      Next        : Layer_Array_Access := null;
      Embeddings  : aliased Model_Runner.Tensors.View;
      Inkling_Output_Query : aliased Model_Runner.Tensors.View;

      --  Qwen4's head mixer (the output hyper-connection's two products and
      --  its norm) and the table of its n-gram hash embedding, with the
      --  scale an FP8 table carries (one otherwise).
      Qwen4_Head_Down, Qwen4_Head_Up, Qwen4_Hash_Table : aliased Model_Runner.Tensors.View;
      Qwen4_Head_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Qwen4_Hash_Scale : Model_Runner.Numerics.Real := 1.0;

      --  Whether Qwen4's prompts are read on the device where it runs a
      --  layer whole (--backend device): the model is the processor's --
      --  its weights read where they lie, its tokens and its prediction
      --  block evaluated there -- and a batch inside the dense reach goes
      --  to the device a layer a submission, its states handed back.
      Qwen4_Device : Boolean := False;

      --  One row a position, added to the token's row before the first
      --  layer. GPT2 learns where a token is instead of rotating for it, so
      --  this is the whole of its position handling and there is no rotation
      --  anywhere in the model. Absent -- and never read -- for every
      --  architecture that rotates.
      Positions   : aliased Model_Runner.Tensors.View;

      --  One row a segment, added beside the token's row and the position's.
      --  Bert learned two and this program uses the first for every position
      --  of a text; a model with no segment embedding never reads this.
      Segments    : aliased Model_Runner.Tensors.View;

      --  The normalization over the sum of those three rows, before the
      --  first layer sees it. Bert normalizes what it embedded; every other
      --  architecture here hands the embedding row to layer zero as it is,
      --  or scales it by a constant, and reads this nowhere.
      Embedding_Norm      : Model_Runner.Tensors.Real_Array_Access;
      Embedding_Norm_Bias : Model_Runner.Tensors.Real_Array_Access;
      Output      : aliased Model_Runner.Tensors.View;
      Output_Norm : Model_Runner.Tensors.Real_Array_Access;

      --  Gemma4's embedding a layer: a row a token of Layer_Input numbers
      --  for every layer at once, and the projection of the token's own
      --  embedding row that is added to it, normalized a layer's slice at
      --  a time by Layer_Projection_Norm. Absent where Layer_Input is
      --  nought.
      Layer_Embeddings      : aliased Model_Runner.Tensors.View;
      Layer_Projection      : aliased Model_Runner.Tensors.View;
      Layer_Projection_Norm : Model_Runner.Tensors.Real_Array_Access;

      --  And the bias for it, for the same reason and the same architecture.
      Output_Norm_Bias : Model_Runner.Tensors.Real_Array_Access;

      --  Added to every logit, for an architecture whose output projection
      --  carries a bias. Null everywhere but Phi2. It is the last thing the
      --  model does, so leaving it out shifts every logit by a fixed amount
      --  and changes which token is chosen wherever two were close.
      Output_Bias : Model_Runner.Tensors.Real_Array_Access;

      --  The scoring head of a reranker, where the pooling type names one:
      --  the first position's state through a dense layer and a logistic,
      --  then a row down to a single number, which is how relevant the text
      --  is to what it was joined to. Null for every model that embeds a
      --  text or generates from it rather than scores it.
      Rank_Dense      : aliased Model_Runner.Tensors.View;
      Rank_Dense_Bias : Model_Runner.Tensors.Real_Array_Access;
      Rank_Out        : aliased Model_Runner.Tensors.View;
      Rank_Out_Bias   : Model_Runner.Tensors.Real_Array_Access;

      --  One divisor per rotated pair, when the model carries the table.
      --  Null otherwise, which is every element one. Decoded once here
      --  rather than read per token: it is a few dozen numbers and the
      --  rotation reads all of them for every head of every layer.
      Rope_Factors : Model_Runner.Tensors.Real_Array_Access := null;

      --  LongRoPE's two tables, kept whole where the file carries both:
      --  which one a session turns by is its own to say, by how far it is
      --  opened -- the long one past the context the model was trained on
      --  and the short one within it (Turns). Rope_Factors is null then.
      --  Null otherwise.
      Rope_Long    : Model_Runner.Tensors.Real_Array_Access := null;
      Rope_Short   : Model_Runner.Tensors.Real_Array_Access := null;
      Words       : aliased Model_Runner.Tokenizer.Vocabulary;
      Chat        : aliased Model_Runner.Templates.Compiled;
      Chat_Present : Boolean := False;
      Chat_Status : Model_Runner.Errors.Error_Info;

      --  The carried format Chat holds, when it holds one rather than the
      --  model's own template; and whether Prepare chose it because the
      --  model's own would not compile. A bounded name rather than a
      --  Chat_Format, so that "none" is the empty string and not a value
      --  the enumeration would have to carry for this one record.
      Chat_Format_Name : String (1 .. 16) := [others => ' '];
      Chat_Format_Used : Natural := 0;
      Chat_Stood_In    : Boolean := False;

      --  What the file says it is sampled with, and which settings those are.
      Sampled_With     : Model_Runner.Sampling.Configuration;
      Sampled_Keys     : Model_Runner.Sampling.Key_Set := Model_Runner.Sampling.No_Keys;
      Accounting  : Model_Runner.Memory.Account;

      --  What the backend this model was prepared for can read. Every tensor
      --  is checked against it while the model loads, so that a format the
      --  backend cannot take is refused with the model rather than found by
      --  a matrix product part way through the first token.
      Able        : Model_Runner.Backend.Capabilities;

      --  How the weights were written into Repacked, when they were. A
      --  merge needs to know, because it may only add to binary32.
      Packing     : Repack_Mode := No_Repack;

      --  Whether a mixture's experts reach the device as whole stacks
      --  rather than a slice at a time. Decided once, at Prepare: a stack
      --  is one matrix to the device's residency, so this is right only
      --  where the whole model fits the device's budget -- read a slice at
      --  a time, a model that does not fit gives back and uploads again
      --  only the slices a token touches, and a stack would be all of them.
      Stacked     : Boolean := False;

      --  The longest batch the device's room holds the answers of, where
      --  a mixture whole on the device leaves it little; Positive'Last
      --  where it is not held (Batch_Limit).
      Batch_Cap   : Positive := Positive'Last;

      --  Whether the device runs only the front half of each layer -- its
      --  normalization, attention or delta rule, projection out and join --
      --  and the processor the feed-forward: a mixture whose stacks do not
      --  fit the device while everything but its experts does.
      Split_Feed : Boolean := False;

      --  Whether a split mixture's front half reads as fast on the
      --  processor as the file lays it out: no matrix of it in a format
      --  the processor wants in panels it does not have there, the device
      --  reading those: Q4_K, Q5_K, Q6_K, Q8_0 and the floating-point
      --  formats. Where false a token stays on the split at every depth
      --  (On_Host_Here): Qwen3-Coder-30B's Q2_K and Q3_K front half
      --  generated 9.9 tokens a second on the processor whole against 23.7
      --  split, 509 positions in.
      Host_Front_Raw : Boolean := False;

      --  The context the device's room was counted for, where Prepare
      --  counted it: a session opened with none named is held to it, and
      --  one opened with more would grow into the matrices' room. Nought
      --  where nothing was counted.
      Device_Context : Natural := 0;

      --  The room the device has for this model's matrices and a
      --  session's cache together, where some of its feed-forward is held
      --  there only until the cache wants the room (Panel_Gate); and the
      --  bytes of matrices it holds within it. Nought where nothing is
      --  held so.
      Feed_Room    : Interfaces.Unsigned_64 := 0;
      Feed_Weights : Interfaces.Unsigned_64 := 0;

      --  Room explicitly withheld from whole mixture layers for adaptive
      --  individual expert slices. Zero keeps adaptive placement dormant.
      Expert_Cache_Room : Interfaces.Unsigned_64 := 0;

      --  What the device was told of this model as it was prepared there:
      --  the first on it, or one beside it whose matrices the budget
      --  holds on top; see Backend.Device.Note_Model. Nought elsewhere.
      Device_Ticket : Natural := 0;

      --  What has been merged into those weights, as a digest of every
      --  adapter's full payload, descriptors and scaling. Zero for a model as its
      --  file describes it.
      --
      --  It is part of what identifies the model because a merge replaces
      --  the weights: a context computed before one describes attention the
      --  merged model never had, and the two would otherwise be
      --  indistinguishable to anything reading a saved context.
      Adapted     : Interfaces.Unsigned_64 := 0;
      Runtime_Pairs : Runtime_Pair_Access := null;
      Runtime_Files : Natural := 0;
      Runtime_Bytes : Interfaces.Unsigned_64 := 0;
      Runtime_Rank, Runtime_Rows : Model_Runner.Numerics.Element_Count := 0;
   end record;

   --  Release model-owned resources through the existing controlled finalization path.
   --  @param Item Model being finalized.
   overriding procedure Finalize (Item : in out Model);

   type Token_History is array (Natural range <>) of Token_Id;
   type Token_History_Access is access Token_History;

   --  What each position's given row was, where one was given: a digest of
   --  a picture's row, nought for a position read from its token.
   type Row_Notes is array (Natural range <>) of Interfaces.Unsigned_64;
   type Row_Notes_Access is access Row_Notes;

   --  What a committed position turns by, for a model whose positions have
   --  three parts: its place, and the position a text token after it
   --  takes. A text token's place is the three parts equal and its next
   --  one more; a picture's row has the picture's start for time and its
   --  own row and column for the rest, and the text after the picture
   --  goes on from the start plus the grid's longer side, which is fewer
   --  positions than the picture has rows. So the rotation's position
   --  parts company with the index in the cache from the first picture
   --  on, and this is what keeps them apart.
   type Rope_Mark is record
      Place : Model_Runner.Kernels.Rotary_Place := (others => 0);
      Next  : Natural := 0;
   end record;

   type Rope_Marks is array (Natural range <>) of Rope_Mark;
   type Rope_Marks_Access is access Rope_Marks;

   --  Which expert a position chose, and which positions chose an expert.
   --
   --  A plain count either way: the arrays are indexed by position times
   --  the picks a position makes, or by the positions gathered for one
   --  expert, and both are as long as a batch is wide.
   type Choice_List is array (Natural range <>) of Natural;
   --  Stable descending expert IDs for exactly 128 finite scores and eight
   --  choices. Equal scores retain the lower ID, including signed zeros.
   --  @param Scores Exactly 128 finite routing scores.
   --  @param Result Eight selected expert indices in stable descending score order, with lower indices winning ties.
   procedure Pick_Eight_Of_128 (Scores : Real_Array; Result : out Choice_List);

   type Choice_Access is access Choice_List;

   --  CPU scheduling descriptors only; never cached routing or activations.
   type Inkling_Route_Plan is record
      Count, Filled, Active_Count, Chunks, Widest : Natural := 0;
      Choices, Listed, Starts, Counts, Active : Choice_Access := null;
      Chunk_Expert, Chunk_Start, Chunk_Count, Ordering : Choice_Access := null;
   end record;
   type Inkling_Route_Plans is array (Natural range <>) of Inkling_Route_Plan;
   type Inkling_Route_Plans_Access is access Inkling_Route_Plans;

   --  How many slots of a ring are told apart in what they hold.
   Ring_Most : constant := 64;
   Lost_Record : constant Natural := Natural'Last;
   type Slot_Records is array (0 .. Ring_Most - 1) of Natural;

   type Head_Winners_Access is access all Model_Runner.Tokenizer.Token_Array;
   type Head_Selection_Access is access constant Model_Runner.Shares.Member_Rows;

   type Feature_Layer_Access is access constant Feature_Layers;

   type Session is limited new Ada.Finalization.Limited_Controlled with record
      --  See Skipped.
      Skipped_Count : Natural := 0;

      --  The token for the call in progress, or null between calls.
      --
      --  Held here rather than passed, and that is a deliberate choice with
      --  a cost. Every product in this engine goes through two procedures,
      --  and those two have twenty callers; threading a parameter to all of
      --  them would put the token where a reader expects it and would also
      --  be twenty places to miss one, silently, in a program where missing
      --  one means a run that cannot be stopped. Set at the top of the two
      --  entry points that take a token and cleared when they return.
      --
      --  Only the device reads it. The other backends are interruptible
      --  between layers, which is where this engine checks; a device is
      --  interruptible between slices of the wait for it, which is inside
      --  one layer and needs the token down there.
      Stopping : Model_Runner.Cancellation.Token_Reference := null;

      --  What this session holds, by category. The plan computes every one
      --  of these before anything is allocated; recording them is what makes
      --  a memory report say where the memory went, and what lets a limit
      --  count the largest thing a session has.
      Accounting : Model_Runner.Memory.Account;

      --  A deterministic simulation of the hot expert set. It is fed by
      --  every router choice, both prompt batches and generated tokens, and
      --  supplies evidence for mixed CPU/device expert execution.
      Expert_Policy : Model_Runner.Expert_Cache.Policy;
      Expert_Cache_Used : Interfaces.Unsigned_64 := 0;
      Expert_Cache_Admissions : Interfaces.Unsigned_64 := 0;
      Expert_Cache_Device_Runs : Interfaces.Unsigned_64 := 0;

      Current    : Session_State := Closed;
      Owner      : access Model'Class := null;
      Context    : Natural := 0;
      Committed  : Natural := 0;

      --  Which block of the device's cache holds this session's keys and
      --  values, or minus one where none does.
      --
      --  The device keeps one cache buffer. A session used to have it to
      --  itself; a round's rows are different sessions reading it side by
      --  side, so it is dealt out in blocks of one session's worth and a
      --  row of a round reads the block its row number names. What the
      --  host holds is the copy of record either way, so a session turned
      --  out of its block loses nothing but the copy.
      Seat       : Integer := -1;

      --  And where that block begins in the buffer, in elements. The
      --  buffer used to be dealt in blocks of one width -- the first
      --  session's -- and a block's base was its seat times that width,
      --  which meant sixteen short-context sessions behind one long one
      --  each took a block the long one's size, and a session wanting
      --  more than the dealt width was refused the cache altogether. Each
      --  session is placed at the first gap that holds what it keeps now,
      --  as a ring is placed in the room of rings, so a block is the size
      --  of the session in it.
      Cache_Base : Model_Runner.Numerics.Element_Count := 0;

      --  A cache dealt in pages rather than one block. A block is a
      --  session's whole context, taken at once and held for its life, so
      --  sixteen members that fill a fraction of their contexts hold the
      --  room for sixteen whole ones. A paged session is given a run of
      --  positions of one layer at a time -- a page -- wherever one is
      --  free, and holds only as many as it has filled.
      --
      --  Pages is the element base of each page, flat across the layers;
      --  Page_First is where each layer's pages begin in it, with a
      --  sentinel last entry so a layer's count is the next entry less its
      --  own. Null, and Paged false, for a session dealt a block, which is
      --  everything until the engine lays one out in pages.
      --  A page is taken only as a position needs it, so a session holds
      --  as many pages as it has filled rather than as many as its context
      --  could hold: Page_Count is how many of each layer's pages have been
      --  dealt so far, and Page_First plus that says which entries of Pages
      --  hold a base. Paged_In is true once any page is held.
      Paged      : Boolean := False;
      Paged_In   : Boolean := False;

      --  The first layer whose pages are in the device's second copy, or
      --  Natural'Last for none: decided when a session takes its first
      --  pages, by whether its context would fit one copy.
      Second_From : Natural := Natural'Last;
      Pages      : Cell_Counts_Access := null;
      Page_First : Cell_Counts_Access := null;
      Page_Count : Cell_Counts_Access := null;

      --  Where each layer's page table was written in the cache, in
      --  elements: the kernels read a position's page out of it. All of
      --  them are written together when the pages grow, a table a layer at
      --  its own place, rather than one rewritten a layer.
      Page_Table_At : Cell_Counts_Access := null;

      --  The highest position the session's pages already reach. Take_Pages
      --  is asked once a layer, all with the one position, so it walks the
      --  layers to grow them only where that position is past this; below
      --  it the pages are all there and it has nothing to do.
      Paged_Upto : Natural := 0;

      --  Positions the device has written into its own block and the host's
      --  copy has not been given yet, counted from Owed_At and none when
      --  Owed_Count is zero.
      --
      --  The host's copy used to be brought up to date at the end of every
      --  call, which is what "the copy of record" above meant: two reads a
      --  layer, twenty-two layers, sixty-four megabytes for a long prompt,
      --  and a wait on each of them. Nothing read those bytes for a run that
      --  neither saves its context nor rolls it, so they are fetched when
      --  something is about to read them instead -- which is
      --  Settle_Cache, and the three places that call it.
      --
      --  A session turned out of its block settles what it owes before
      --  the block goes, so a range recorded here is still in the block it
      --  was written to when it is asked for.
      --
      --  Every layer of the call has to have gone over whole for the
      --  positions to be owed rather than read. A layer that wrote the
      --  host's copy itself may not have written the device's, so reading
      --  its rows back out of the block would put whatever is there over a
      --  good copy, and a call of some layers one way and some the other
      --  reads the whole ones back there and then. No model this program
      --  reads mixes them -- a layer goes over whole or the session has no
      --  block at all, which the model and the device decide between them
      --  and not the layer -- so that reading back was measured, over the
      --  suite and six models, and never once happened.
      Owed_At    : Natural := 0;
      Owed_Count : Natural := 0;

      --  The committed keys and values, in one precision or the other.
      --  Exactly one pair is allocated; the other stays null, which is what
      --  the reads below test rather than carrying a converted copy.
      Held       : Cache_Precision := Exact;

      --  And how the values are held, which is Held unless the session
      --  was opened with another packed storage for them.
      Held_Values : Cache_Precision := Exact;

      --  Whether the session asked for halves and got them on the device,
      --  where the host's copy is exact and the device attends out of its
      --  own half-precision copy: what Precision reports as Halved.
      Device_Halves : Boolean := False;

      --  Whether the values are the keys' own rows: a latent read absorbed,
      --  whose value is its key past the rotated slice, kept once. Values
      --  and Half_Values are then Keys and Half_Keys, a layer's values
      --  begin that slice into its keys (At_Values), and a position's
      --  value is a key's width from the last (Value_Stride). Nothing is
      --  stored for the values, and a copy of the keys is one of them.
      Values_In_Keys : Boolean := False;
      Keys       : Model_Runner.Tensors.Real_Array_Access := null;
      Values     : Model_Runner.Tensors.Real_Array_Access := null;
      Half_Keys  : Model_Runner.Tensors.Half_Array_Access := null;
      Half_Values : Model_Runner.Tensors.Half_Array_Access := null;

      --  The block past the stack's own keys and values, in full, where the
      --  stack's cache is not: the block only proposes, attends over its
      --  own positions alone, and reads them with the exact kernel, so it
      --  keeps them so whatever the stack keeps -- one layer's worth. Null
      --  where the stack's cache is exact and holds them itself.
      Next_Keys   : Model_Runner.Tensors.Real_Array_Access := null;
      Next_Values : Model_Runner.Tensors.Real_Array_Access := null;

      --  How many of those positions the block's pages on the device hold
      --  as the host's arrays do, from the first: where Draft_Next attends
      --  on the device it puts the rest there first. Lowered by whatever
      --  writes the host's rows and not the device's (Feed_Next, a draft
      --  on the processor) and nought wherever the pages are dealt again
      --  or the positions move.
      Next_Device_Upto : Natural := 0;

      --  And the third storage: bytes, with scales for the integer formats.
      --  Q8 holds a signed value biased by 128 and a scale per row; Q4 has a
      --  scale per block. Float_Eighth holds an OCP E4M3FN value directly;
      --  its allocated scale slots are unused and keep the shared byte-cache
      --  lifecycle simple.
      Byte_Keys    : Model_Runner.Bytes.Byte_Array_Access := null;
      Byte_Values  : Model_Runner.Bytes.Byte_Array_Access := null;
      Key_Scales   : Model_Runner.Tensors.Real_Array_Access := null;
      Value_Scales : Model_Runner.Tensors.Real_Array_Access := null;
      History    : Token_History_Access := null;
      Notes      : Row_Notes_Access := null;

      --  One mark a position, for a model whose positions have three
      --  parts; null for every other model, whose rotation reads the
      --  index. Marked counts how many are written, from zero.
      Marks      : Rope_Marks_Access := null;
      Marked     : Natural := 0;
      Activation : Model_Runner.Tensors.Real_Array_Access := null;
      --  Exclusive per-invocation slots; pooled jobs complete before reuse.
      --  Shared batch packing is separate from worker and output-head slots.
      Mixture_Super, Mixture_Plain : Model_Runner.Backend.CPU.Packed_Rows;
      Verify_Normals : Model_Runner.Tensors.Real_Array_Access := null;
      Verify_Count : Natural := 0;
      Compact_Verify : Boolean := False;
      Expert_Packed : Expert_Packed_Array (0 .. 2 * (Model_Runner.Backend.CPU.Max_Workers + 1) - 1);
      Expert_Work : Inkling_Decoded_Array (0 .. 4 * (Model_Runner.Backend.CPU.Max_Workers + 1) - 1) := [others => null];
      --  A generated token's experts cut by rows: each expert's gate and up
      --  rows (two rooms an expert) and its packed middle, shared by the
      --  items that compute its halves.
      Expert_Split_Rows : Inkling_Decoded_Array (0 .. 2 * Expert_Split_Most - 1) := [others => null];
      Expert_Split_Packed : Expert_Packed_Array (0 .. Expert_Split_Most - 1);
      Inkling_Conv_Backup : Model_Runner.Tensors.Real_Array_Access := null;
      Inkling_Workspace : Model_Runner.Tensors.Real_Array_Access := null;
      Qwen4 : Qwen4_State_Access := null;
      Inkling_Arena : Model_Runner.Tensors.Real_Array_Access := null;
      Inkling_Head_Rows : Model_Runner.Tensors.Real_Array_Access := null;
      Inkling_Decoded : Inkling_Decoded_Access := null;
      Inkling_Scale_Data : Inkling_Decoded_Access := null;
      Inkling_Scale_Priorities : Inkling_Scale_Totals_Access := null;
      Inkling_Scale_Bytes : Interfaces.Unsigned_64 := 0;
      Inkling_Layer_Scale_Bytes : Inkling_Scale_Totals_Access := null;
      Inkling_Device_Runs : Natural := 0;
      Inkling_Device_Extra : Model_Runner.Numerics.Element_Count := 0;
      Inkling_Device_Base : Model_Runner.Numerics.Element_Count := Model_Runner.Numerics.Element_Count'Last;
      Inkling_Device_Marks : Cell_Counts_Access := null;

      Inkling_Head_Selection : Head_Selection_Access := null;
      Inkling_Plans : Inkling_Route_Plans_Access := null;
      Inkling_Plan_Slot : Natural := 0;
      Draft_Residual_Packed : Model_Runner.Backend.CPU.Packed_Rows;
      Draft_Residual_Runs : Interfaces.Unsigned_64 := 0;
      Inkling_Plan_Hits, Inkling_Plan_Misses : Interfaces.Unsigned_64 := 0;
      Inkling_Batched_Reductions : Interfaces.Unsigned_64 := 0;
      Inkling_Greedy_Rows : Head_Winners_Access := null;
      Inkling_Greedy_Head : Boolean := False;
      Inkling_Greedy_Forbid : Token_Id := Model_Runner.Tokenizer.No_Token;
      Inkling_Greedy_Result : Token_Id := Model_Runner.Tokenizer.No_Token;
      Inkling_Partial_Row : Boolean := False;
      Inkling_Last_Row_Valid : Boolean := False;
      Inkling_Check_Valid : Boolean := False;
      Inkling_Check_At : Natural := 0;
      Inkling_Check_Rows : Model_Runner.Tensors.Real_Array_Access := null;
      Inkling_Rewinds : Inkling_Decoded_Array (0 .. 6) := [others => null];
      Inkling_Rewind_Convs : Inkling_Decoded_Array (0 .. 6) := [others => null];
      Inkling_Rewind_At : Inkling_Boundaries := [others => 0];
      Inkling_Rewind_Next : Natural range 0 .. 3 := 0;
      --  Slot zero may hold the explicit conversation checkpoint. The
      --  remaining slots still rotate; no extra state allocation is needed.
      Inkling_Prefix_Held : Boolean := False;
      Inkling_Query_Tile : Positive := 8;
      Inkling_Replayed_Tokens : Interfaces.Unsigned_64 := 0;
      Normalized : Model_Runner.Tensors.Real_Array_Access := null;
      Query      : Model_Runner.Tensors.Real_Array_Access := null;
      Key_Row    : Model_Runner.Tensors.Real_Array_Access := null;
      Value_Row  : Model_Runner.Tensors.Real_Array_Access := null;
      Attention  : Model_Runner.Tensors.Real_Array_Access := null;

      --  DeepSeek's latent scratch: the query latent, the key-value latent
      --  and its rotated slice, the normalized key-value latent, and the up
      --  projection out a head that carries a nope key and a value. Null
      --  for every architecture but DeepSeek.
      MLA_Q_Lat  : Model_Runner.Tensors.Real_Array_Access := null;
      MLA_KV_Lat : Model_Runner.Tensors.Real_Array_Access := null;
      MLA_C_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      MLA_KV     : Model_Runner.Tensors.Real_Array_Access := null;

      --  Absorbed, the query projection's heads at their own width, before
      --  each is folded into a latent query in Query; and the blends taken
      --  back out a head through the value up-projection, which the output
      --  projection reads where it reads Attention otherwise. Null where the
      --  attention is not absorbed.
      MLA_Q_Heads : Model_Runner.Tensors.Real_Array_Access := null;
      MLA_Blend   : Model_Runner.Tensors.Real_Array_Access := null;

      --  Room for one head, for an architecture that normalizes each of them
      --  before the rotation. Null for one that does not.
      Head_Row   : Model_Runner.Tensors.Real_Array_Access := null;
      Scores     : Model_Runner.Tensors.Real_Array_Access := null;

      --  How far apart the score rows of two heads are. One row a head
      --  rather than one for all of them, so that a share of the heads can
      --  be blended beside another share; a head's scores are written,
      --  softmaxed and read back inside its own iteration, and two heads
      --  sharing a row is two heads answering with each other's arithmetic.
      Score_Room : Model_Runner.Numerics.Element_Count := 0;

      --  Where this session's time went, and whether to keep asking.
      Spent      : Phase_Times := [others => 0.0];
      Budgeting  : Boolean := False;

      --  The rotation's angles for the position being written, kept from
      --  one layer to the next: a token's layers turn by the same angles
      --  wherever their base and stretch agree.
      Turned       : Boolean := False;
      Turned_At    : Natural := 0;
      Turned_Base  : Model_Runner.Numerics.Wide_Real := 0.0;
      Turned_Scale : Model_Runner.Kernels.Rotary_Scaling;
      Turned_Pairs : Model_Runner.Numerics.Element_Count := 0;
      --  Whether the kept table was made with the file's divisors, which
      --  LFM3 applies on its full layers and not its windowed ones.
      Turned_Factored : Boolean := False;
      Turned_Cos   : Model_Runner.Numerics.Wide_Real_Array (0 .. 255) :=
        [others => 1.0];
      Turned_Sin   : Model_Runner.Numerics.Wide_Real_Array (0 .. 255) :=
        [others => 0.0];

      Gate       : Model_Runner.Tensors.Real_Array_Access := null;
      Up         : Model_Runner.Tensors.Real_Array_Access := null;

      --  What a mixture of experts needs beyond the dense block: the
      --  router's scores, the sum being accumulated over the chosen experts,
      --  and the one expert's output being added into it. All three are null
      --  for a dense model, which allocates none of them.
      Routing    : Model_Runner.Tensors.Real_Array_Access := null;
      Mixture    : Model_Runner.Tensors.Real_Array_Access := null;

      --  Room for a normalization that happens on the way out of a
      --  sublayer, which needs a buffer as wide as the embedding and cannot
      --  borrow one that is holding something: the query buffer was tried
      --  and is a head's width, so it was too small and the pass failed as
      --  an invariant violation rather than as anything a reader could act
      --  on. Allocated only for an architecture that normalizes that way.
      Post_Room  : Model_Runner.Tensors.Real_Array_Access := null;

      --  The layer's input, kept across the attention join for the code
      --  variant of jina-bert-v2, whose third normalization adds it once
      --  more. Allocated for a model carrying that normalization alone.
      Kept_Input : Model_Runner.Tensors.Real_Array_Access := null;

      --  Gemma4's embedding a layer for the position being evaluated --
      --  every layer's Layer_Input numbers, end to end -- the room it is
      --  worked out in, and a layer's gate. Null for a model without one.
      Layer_Inputs : Model_Runner.Tensors.Real_Array_Access := null;
      Layer_Room   : Model_Runner.Tensors.Real_Array_Access := null;
      Layer_Gate   : Model_Runner.Tensors.Real_Array_Access := null;

      --  One layer's slice of Layer_Inputs a position, laid end to end,
      --  as the device's whole layer reads it. Null until asked.
      Layer_Slice  : Model_Runner.Tensors.Real_Array_Access := null;

      --  Gemma4's mixture: its dense feed-forward's answer, kept while the
      --  experts run, and the experts' own input. Null for every other
      --  model.
      Shared_Answer : Model_Runner.Tensors.Real_Array_Access := null;
      Expert_Input  : Model_Runner.Tensors.Real_Array_Access := null;
      Expert_Row : Model_Runner.Tensors.Real_Array_Access := null;

      --  Room for every chosen expert's two arms at once.
      --
      --  A mixture multiplies its input by the gate and the up matrix of
      --  each expert it chose, and those all read THE SAME INPUT -- so they
      --  are a group, and a group is one submission. They were sixteen: two
      --  a expert, eight experts, forty-eight layers, which is one thousand
      --  five hundred and thirty-six submissions a token where the dense
      --  path takes one a layer. Each arm wants its own array because that
      --  is what a group's targets are, so they are held here rather than
      --  allocated a layer.
      --
      --  Null for a model with no experts, which allocates none of it.
      Expert_Arms : Model_Runner.Tensors.Group_Room_Access := null;

      --  The gated results of every chosen expert, end to end, and the room
      --  their down projections write into.
      --
      --  The down projections differ in their input as well as their
      --  matrix, so they are not a group of one activation -- but laid end
      --  to end in one they are still one submission, which is what the
      --  stride on a group is for. Eight submissions a layer become one.
      Expert_Feeds : Model_Runner.Tensors.Real_Array_Access := null;
      Expert_Outs  : Model_Runner.Tensors.Group_Room_Access := null;

      --  What a gathered mixture hands back: every chosen expert's
      --  projection down, one after another, before the shares weight
      --  them. Taken when the model is Stacked and the device is asked.
      Mixed        : Model_Runner.Tensors.Real_Array_Access := null;

      --  What a batch's mixture needs, to read every expert's matrices once
      --  a layer instead of once for every position that chose them.
      --
      --  A batch has no one matrix to multiply the whole of it by, which is
      --  why the mixture ran a position at a time however many were handed
      --  in -- and an expert chosen by seven positions of a hundred and ten
      --  had its three matrices read seven times. Gathered the other way
      --  round, by expert rather than by position, each is read once and
      --  multiplied by every position that chose it at once.
      --
      --  Taken at the first batch that needs them and grown if a later one
      --  is wider, because their size is the batch's and a session does not
      --  know what batches it will see. Null for a dense model and for a
      --  mixture on the processor, which pays nothing for a submission and
      --  reads its weights out of the same memory either way.
      Route_Rows : Model_Runner.Tensors.Real_Array_Access := null;
      Pick_Which : Choice_Access := null;
      Pick_Share : Model_Runner.Tensors.Real_Array_Access := null;
      Gather_In  : Model_Runner.Tensors.Real_Array_Access := null;
      Gather_A   : Model_Runner.Tensors.Real_Array_Access := null;
      Gather_B   : Model_Runner.Tensors.Real_Array_Access := null;
      Gather_Out : Model_Runner.Tensors.Real_Array_Access := null;
      Ranked     : Model_Runner.Tensors.Real_Array_Access := null;
      Gathered   : Choice_Access := null;
      Plan       : Model_Runner.Memory.Session_Plan;
      Team       : Model_Runner.Backend.CPU.Pool_Reference := null;

      --  Which roles' products quantize their activations, taken from the
      --  backend's default as the session opens and handed to every
      --  product it asks for: another session set up in another arithmetic
      --  while this one runs changes nothing here.
      Arithmetic : Model_Runner.Backend.CPU.Role_Set :=
        Model_Runner.Backend.CPU.No_Role;
      Adapter_Rank, Adapter_Output : Model_Runner.Tensors.Real_Array_Access := null;
      Adapter_Charged : Interfaces.Unsigned_64 := 0;

      --  Which of LongRoPE's two tables this session turns by: the long
      --  one where it is opened past the context the model was trained on.
      --  The session's, not the model's -- chosen by writing the model's
      --  one table, a second session opened to another reach turned the
      --  first one's positions by the other table halfway through.
      Long_Rope : Boolean := False;

      --  Whether this session's products go to the processor's pool
      --  whatever the model's backend: set while a mixture's feed-forward
      --  runs for a model whose experts the device does not hold, and
      --  whose layers the device runs the front half of (Split_Feed), and
      --  while a split dense model's layer runs whose gate, up and down
      --  the processor holds (Layer.Host_Feed).
      Host_Feed  : Boolean := False;

      --  Whether this call runs on the processor whole, its attention and
      --  its head as well as its feed-forward: a token or a round of a
      --  split mixture's (On_Host_Here), its cache the host's copy.
      On_Host    : Boolean := False;

      --  The first position whose keys and values the device's pages lack,
      --  written by a call on the processor while the session kept them;
      --  Natural'Last where they lack none. The next pass on the device
      --  writes the positions from here on into them (Take_Pages).
      Device_Behind : Natural := Natural'Last;
      Logit_Row  : Model_Runner.Tensors.Real_Array_Access := null;

      --  How the cache is cut up, one entry a layer.
      --
      --  It used to be one number: every layer held the whole context and a
      --  position sat at its own index. A layer that slides a window can
      --  never read further back than the window, so it is given the window
      --  and a margin instead, and a position sits at its distance from the
      --  lowest one the layer still holds. Origin is that lowest position
      --  and is the only one of these that moves.
      --
      --  Null until the session is opened, and null for a session that
      --  holds nothing.
      Cells     : Cell_Counts_Access := null;
      At_Keys   : Cell_Counts_Access := null;
      At_Values : Cell_Counts_Access := null;
      At_Rows   : Cell_Counts_Access := null;

      --  Something being told what every product was given, or null.
      --  Borrowed only within Evaluate_Features, never retained across calls.
      Feature_Request : Feature_Layer_Access := null;
      Feature_Rows : Model_Runner.Tensors.Real_Array_Access := null;
      Feature_Start : Natural := 0;
      Draft_Features, Draft_Work, Draft_Context :
        Model_Runner.Tensors.Real_Array_Access := null;

      Seen      : Watcher_Access := null;
      Origin    : Cell_Counts_Access := null;

      --  What a linear layer keeps instead of keys and values: the last
      --  Conv_Kernel - 1 positions' mixed projections, Mix_Width each,
      --  and the state, State_Size by State_Size a value head. One of
      --  each a linear layer, laid one after another in layer order,
      --  is a slot; a full attention layer has no room in it and a
      --  linear one has no cells.
      --
      --  Kept_States + 1 slots, a ring indexed by position: a position
      --  reads the slot before its own and writes its own, so the slots
      --  behind the newest hold the states as they were Kept_States
      --  positions back, which is what a rewind restores, since a state
      --  summarizes everything and cannot be walked back. One slot where
      --  nothing is kept, read and written in place. Kept as slots rather
      --  than copied into a ring after each position because the copy
      --  was eighteen megabytes a position on Qwen3.5-0.8B and most of
      --  what a draft's verification cost.
      Conv_State  : Model_Runner.Tensors.Real_Array_Access := null;
      Delta_State : Model_Runner.Tensors.Real_Array_Access := null;
      Kept_States : Natural := 0;

      --  One past the highest position written since the ring was
      --  last empty: the ring reaches Kept_States positions back from
      --  there. A rewind leaves it, since the slots past the position
      --  still hold what was written there and a later rewind's slot is
      --  intact only if nothing has come round to it.
      Kept_Newest : Natural := 0;

      --  See Draft_Memo.
      Drafting_Memo : Draft_Memo;

      --  The lowest position whose slot holds a state the ring was
      --  written with: where the ring was last made from one state --
      --  made anew (Keep_States), adopted, or restored from a checkpoint
      --  -- the slots behind it hold nothing. Nought for a ring filled
      --  from the front.
      Ring_Floor : Natural := 0;

      --  What each slot of the ring holds on the device, where a check
      --  left records there rather than states (Replay_States): nought
      --  for a state, the position whose state the record makes, or
      --  Lost_Record where the state it began from is gone. The first
      --  Ring_Most slots only; a longer ring never holds records.
      Record_Of : Slot_Records := [others => 0];

      --  The position whose slot a run's rule makes a state of from the
      --  records before it, the run after a rewind into a check: a state
      --  once that run is committed (Record_At). Nought for none.
      Made_At : Natural := 0;

      --  The host's plan for a batch whose first slot holds a record: the
      --  position it starts at and the one its state is made from, the
      --  same where there is nothing to make (Linear_Chunk).
      Carry_At   : Natural := 0;
      Carry_Base : Natural := 0;

      --  Whether the device's copy of the ring is the newer: a linear
      --  layer taken whole on the device wrote its slots there, and the
      --  host's copy above is brought home before anything here reads
      --  it. The device holds one session's ring at a time, and a
      --  session that takes the room from another brings that one's
      --  home first.
      State_On_Device : Boolean := False;

      --  Whether the host has written its copy of the ring since it last went
      --  to the device or was made nought: a seat freshly taken is noughts, and
      --  where nothing is committed yet the copy is taken to be noughts too --
      --  unless a layer on the host has already written it, as a Jamba's
      --  mixture layer does before its first Mamba layer on the device is
      --  seated.
      Ring_Written : Boolean := False;

      --  The linear states at Check_At, kept by Mark_Checkpoint; Check_At
      --  is nought where none is kept.
      Check_State : Model_Runner.Tensors.Real_Array_Access := null;
      Check_Conv  : Model_Runner.Tensors.Real_Array_Access := null;
      Check_At    : Natural := 0;

      --  Whether the session's seat on the device holds a slot past its
      --  ring for the checkpoint (Hold_Checkpoints), and whether the
      --  checkpoint at Check_At is there rather than in Check_State and
      --  Check_Conv.
      Check_Slot      : Boolean := False;
      Check_On_Device : Boolean := False;

      --  Where the session's ring lies in the device's state room, in
      --  elements, while it holds a seat there; every session seated has
      --  a ring of its own, so a round's members run their rule on the
      --  device side by side.
      State_Base   : Model_Runner.Numerics.Element_Count := 0;
      State_Seated : Boolean := False;

      --  Room a linear layer's answers take on the way through: the
      --  mixed projections, the gate, the decays and rates, the blend;
      --  and a mixture's shared expert's arms.
      Query_Full : Model_Runner.Tensors.Real_Array_Access := null;
      Head_Gate  : Model_Runner.Tensors.Real_Array_Access := null;
      Mix_Row    : Model_Runner.Tensors.Real_Array_Access := null;
      Z_Row      : Model_Runner.Tensors.Real_Array_Access := null;
      Alpha_Row  : Model_Runner.Tensors.Real_Array_Access := null;
      Beta_Row   : Model_Runner.Tensors.Real_Array_Access := null;

      --  Mamba's scratch for one position: the input projected to the inner
      --  activation and its gate (Mamba_XZ), the convolved inner activation
      --  (Mamba_X), the projection to the time step and B and C (Mamba_DBC),
      --  the time step projected up (Mamba_DT) and the scan's answer before
      --  the projection back (Mamba_Y). Null for every other architecture.
      Mamba_XZ   : Model_Runner.Tensors.Real_Array_Access := null;
      Mamba_X    : Model_Runner.Tensors.Real_Array_Access := null;
      Mamba_DBC  : Model_Runner.Tensors.Real_Array_Access := null;
      Mamba_DTR  : Model_Runner.Tensors.Real_Array_Access := null;
      Mamba_DT   : Model_Runner.Tensors.Real_Array_Access := null;
      Mamba_Y    : Model_Runner.Tensors.Real_Array_Access := null;

      --  Mamba's scan's step sizes and decays, a channel's and a channel's
      --  states' worth at the channel: allocated a share a layer they were
      --  a zeroed tens of kilobytes on every worker every token.
      Mamba_Steps  : Model_Runner.Tensors.Real_Array_Access := null;
      Mamba_Decays : Model_Runner.Tensors.Real_Array_Access := null;

      --  And Mamba2's for a batch, kept from one batch to the next and grown
      --  when a batch is longer: the projection in, the convolved rows and
      --  the scan's answer. Allocating them a layer zeroed a megabyte and a
      --  half a layer while the workers waited.
      Mamba_Batch_XZ : Model_Runner.Tensors.Real_Array_Access := null;
      Mamba_Batch_X  : Model_Runner.Tensors.Real_Array_Access := null;
      Mamba_Batch_Y  : Model_Runner.Tensors.Real_Array_Access := null;

      --  RWKV6's scratch for one position: the two normalized inputs and
      --  the residual between the sublayers (Rwkv_N1/Rwkv_Inp/Rwkv_N2), the
      --  five mixed streams laid end to end (Rwkv_Mix), the shift's
      --  data-dependent part (Rwkv_Lora), the decay's (Rwkv_WLora), the
      --  four projected rows the state reads (Rwkv_R/K/V/G), the decay a
      --  channel (Rwkv_W), the state's answer (Rwkv_Y) and the channel
      --  mix's key row (Rwkv_CK). Null for every other architecture.
      Rwkv_N1    : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_Inp   : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_N2    : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_Mix   : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_Lora  : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_WLora : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_Rr    : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_Kk    : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_Vv    : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_Gg    : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_Ww    : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_Y     : Model_Runner.Tensors.Real_Array_Access := null;
      Rwkv_CK    : Model_Runner.Tensors.Real_Array_Access := null;

      Blend_Row  : Model_Runner.Tensors.Real_Array_Access := null;
      Shared_Row : Model_Runner.Tensors.Real_Array_Access := null;
      Shared_Up_Row : Model_Runner.Tensors.Real_Array_Access := null;
      Shared_Out_Row : Model_Runner.Tensors.Real_Array_Access := null;

      --  And the same three for a batch, as wide as the batch that last
      --  asked, taken when it asks.
      Shared_Rows_A   : Model_Runner.Tensors.Real_Array_Access := null;
      Shared_Rows_B   : Model_Runner.Tensors.Real_Array_Access := null;
      Shared_Rows_Out : Model_Runner.Tensors.Real_Array_Access := null;

      --  The shared expert's answer for a generated token, scaled, where
      --  the device made it after the layer's front half; and whether it
      --  is there for the mixture about to run.
      Shared_Given : Model_Runner.Tensors.Real_Array_Access := null;
      Shared_Ready : Boolean := False;

      --  The last evaluated position's final state, and room for the
      --  next block's input: the two normalized halves side by side.
      Last_Final : Model_Runner.Tensors.Real_Array_Access := null;
      Next_Input : Model_Runner.Tensors.Real_Array_Access := null;
      Has_Final  : Boolean := False;
   end record;

   --  Release session-owned buffers, caches and model-session accounting during controlled finalization.
   --  @param Item Session being finalized.
   overriding procedure Finalize (Item : in out Session);

   --  Internal Qwen4 batch evaluator, also used to prepare a deterministic queued-front regression.
   --  @param Item Session to evaluate.
   --  @param Source Prepared model.
   --  @param Tokens Tokens for this call.
   --  @param Row Last distribution, or null.
   --  @param Every All distributions, or null.
   --  @param Every_At First destination element.
   --  @param Status Evaluation outcome.
   --  @param States Destination for final streams, or null.
   --  @param States_At First final-stream element.
   --  @param Next_From Input streams for a prediction call, or null.
   --  @param Next_From_At First prediction input element.
   --  @param Cell Prediction cache position.
   --  @param Head_Rows Restricted head width, or zero.
   --  @param Ahead Following batch to prepare beside this call.
   --  @param Front_Ready Whether the front has already been computed.
   --  @param Front_Only Compute only the split's processor front.
   --  @param Front_At Offset of a front being prepared ahead.
   procedure Qwen4_Evaluate
     (Item : in out Session; Source : Model'Class; Tokens : Model_Runner.Tokenizer.Token_Array;
      Row : Model_Runner.Tensors.Real_Array_Access; Every : Model_Runner.Tensors.Real_Array_Access;
      Every_At : Element_Count; Status : out Model_Runner.Errors.Error_Info;
      States : Model_Runner.Tensors.Real_Array_Access := null; States_At : Element_Count := 0;
      Next_From : Model_Runner.Tensors.Real_Array_Access := null; Next_From_At : Element_Count := 0;
      Cell : Natural := 0; Head_Rows : Element_Count := 0;
      Ahead : Model_Runner.Tokenizer.Token_Array := [];
      Front_Ready : Boolean := False;
      Front_Only : Boolean := False; Front_At : Natural := 0);

end Model_Runner.Llama;
