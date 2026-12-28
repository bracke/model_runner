with Model_Runner.GGUF;
with Model_Runner.Bytes;

--  The tiny executable model used by the inference tests.
--
--  Its shape is deliberately small enough to reason about by hand and large
--  enough to exercise every structural feature the supported profile has:
--  more than one layer, more than one attention head, fewer key-value heads
--  than query heads so that grouped-query attention is real, a rotary width
--  narrower than the head, and a separate output projection.
--
--     vocabulary       16      layers             2
--     embedding         8      attention heads    2
--     feed-forward     12      key-value heads    1
--     head size         4      rotary width       4
--     context          16
--
--  Weights come from a fixed integer sequence, so the file has the same bytes
--  on every host and a logit vector can be compared exactly between runs.
package Tiny_Model is

   Vocabulary   : constant := 16;
   Embedding    : constant := 8;
   Feed_Forward : constant := 12;
   Layers       : constant := 2;
   Heads        : constant := 2;
   KV_Heads     : constant := 1;
   Head_Size    : constant := 4;
   Context      : constant := 16;

   --  The floor every centring architecture's normalization states, off
   --  the 1e-5 a reader takes where a file states none.
   Centring_Epsilon : constant := 1.0E-4;

   --  Write the fixture where the suite reads it, at fixtures/tiny-model.gguf
   --  relative to the tests crate.
   --
   --  `tests/fixtures/*.gguf` is ignored by git: a model file is not
   --  committed unless its licence plainly allows it, and that rule is meant
   --  to keep the decision from being made by accident. The consequence went
   --  unnoticed -- four tests read a file the repository does not carry, so
   --  they passed on a machine where `tests fixtures` had been run and failed
   --  on every clean checkout, which is what continuous integration is. The
   --  suite had been reporting green against a file that only existed here.
   --
   --  Any test that reads the fixture writes it first. The bytes are fixed,
   --  so writing it again writes the same file, and a run that writes it
   --  needs nothing left behind by an earlier one.
   procedure Write_Suite_Fixture;

   --  Independent small 24-layer, three-visit Inkling fixture. Its dimensions
   --  are reduced, its vocabulary is padded and its four experts select two.
   --  Faults alter one contract at a time without malformed GGUF framing.
   type Inkling_Fault is
     (Inkling_Valid, Inkling_Missing_Parameter, Inkling_Wrong_Parameter_Type,
      Inkling_Nonfinite_Parameter, Inkling_Wrong_Loops, Inkling_Variable_Loops,
      Inkling_Bad_Pattern, Inkling_Heterogeneous_Heads, Inkling_Bad_Vocabulary,
      Inkling_Missing_Tensor, Inkling_Wrong_Expert_Shape, Inkling_Extra_Tensor,
      Inkling_Omitted_Optionals, Inkling_Nonfinite_Weight, Inkling_Zero_Controls, Inkling_Alternate_Softcap,
      Inkling_Aligned_Heads);

   --  @param Result Complete synthetic GGUF bytes; caller frees them.
   --  @param Fault Single deliberate defect, or the valid/default fixture.
   --  @param Quantized Widen the synthetic model and encode eligible projections as Q8_0.
   --  @param Room Declared context capacity.
   --  @param Uniform_Router Zero router weights to exercise stable resident expert sets.
   --  @param Down_Format Native quantization for synthetic expert down weights.
   --  @param Head_Width Aligned synthetic attention width; the default preserves existing fixture bytes.
   procedure Build_Inkling
     (Result : out Model_Runner.Bytes.Byte_Array_Access;
      Fault : Inkling_Fault := Inkling_Valid;
      Quantized : Boolean := False;
      Room : Positive := 32;
      Uniform_Router : Boolean := False;
   Down_Format : Model_Runner.GGUF.Tensor_Type := Model_Runner.GGUF.Type_Q8_0;
      Head_Width : Positive := 32);

   --  @param Path Destination for the deterministic synthetic Inkling GGUF.
   --  @param Quantized Encode the wider byte-quantized fixture.
   --  @param Room Declared context capacity.
   --  @param Fault Optional deliberate numerical defect or zero controls.
   --  @param Head_Width Aligned attention width; the default keeps existing fixture bytes.
   procedure Write_Inkling
     (Path : String; Quantized : Boolean := False; Room : Positive := 32;
      Fault : Inkling_Fault := Inkling_Valid; Head_Width : Positive := 32);

   --  Build a tiny deterministic Qwen4 (`qwen4exp`): four trunk blocks
   --  (three of the gated delta rule, the fourth full attention), the
   --  hash embedding before the second, a prediction block past the
   --  trunk, sixteen single-letter tokens.
   --  @param Result Complete synthetic GGUF; caller frees it.
   --  @param Top_K The indexer's selection budget in positions: the
   --  attention is the dense one for the first Top_K + 3 positions.
   --  @param Host_Attention Add a full attention layer before the split.
   procedure Build_Qwen4
     (Result : out Model_Runner.Bytes.Byte_Array_Access; Top_K : Positive := 64; Host_Attention : Boolean := False);

   --  @param Path Destination for the Qwen4 fixture Build_Qwen4 makes.
   --  @param Top_K As Build_Qwen4's.
   --  @param Host_Attention Add a full attention layer before the split.
   procedure Write_Qwen4 (Path : String; Top_K : Positive := 64; Host_Attention : Boolean := False);

   --  Build the small DSpark framing around independently generated payloads.
   --  @param Result Complete synthetic GGUF; caller frees it.
   procedure Build_DSpark (Result : out Model_Runner.Bytes.Byte_Array_Access);

   --  Write the DSpark model into obj on every call, without an ignored input.
   --  @return The freshly constructed test model path.
   function DSpark_Fixture return String;

   --  Where that fixture is, for a test to name.
   Suite_Fixture : constant String := "fixtures/tiny-model.gguf";

   --  Which format the weight matrices use. The norms and the small vectors
   --  stay binary32 in both, as they do in a real quantized model.
   type Weight_Format is
     (F32, F16, BF16, Q4_0, Q4_1, Q5_0, Q5_1, Q8_0,
      Q2_K, Q3_K, Q4_K, Q5_K, Q6_K, IQ4_NL, IQ4_XS, IQ3_S, IQ2_XXS,
      IQ2_XS, IQ2_S, IQ3_XXS, IQ1_S, IQ1_M,
      TQ1_0, TQ2_0, Q1_0, Q2_0,
      MXFP4, NVFP4);

   --  Write the fixture to disk.
   --
   --  @param Path Destination path; overwritten if it exists.
   --  Which architecture the file declares. Each is the same shape with a
   --  difference: Qwen2 a bias on each attention projection, Qwen3 a
   --  normalization of every query and key head instead, Qwen3_MoE the same
   --  under its own metadata prefix.
   --  Gemma is written with normalization weights around zero rather than
   --  around one, because that is what its gain convention means and a
   --  fixture that wrote them around one would be a fixture where reading
   --  the convention wrongly still gives the right answer.
   --  Bert is the one that does not generate: bidirectional, normalizing
   --  after each residual add rather than before each sublayer, with a
   --  learned row for the position and another for the segment, and no
   --  projection to a distribution at all.
   --  Qwen35 is the hybrid: with two blocks and a full attention layer in
   --  every second, its first layer is linear -- a gated delta rule over
   --  a state of Linear_State by Linear_State a value head, Linear_Heads
   --  key heads and as many value heads, after a convolution Linear_Taps
   --  long -- and its second attends in full with a gate beside each head
   --  and a normalization of every query and key head, as Qwen3 does.
   --  Lfm3 is LiquidAI's: four blocks, a gated short convolution
   --  Linear_Taps long where the index is even and attention where it is
   --  odd -- the last of them windowed where the shape asks for a window,
   --  the other seeing everything -- each sublayer's output normalized
   --  before it joins the residual, as Gemma2's is. Dense whatever the
   --  shape asks: the mixed fixture is its plain one.
   type Fixture_Architecture is
     (Llama, Qwen2, Qwen3, Qwen3_MoE, Qwen3_VL, GPT_OSS, Gemma, Gemma2, Gemma3, Phi3,
      Falcon, Phi2, GPT2, Bert, Nomic_Bert, Jina_Bert_V2, Qwen35, Granite,
      Olmo2, Glm4, Starcoder2, Stablelm, Gptneox, Internlm2, Baichuan, Mpt,
      Chatglm, Command_R, Mamba, Mamba2, Rwkv6, Jamba, Deepseek2, Mellum,
      Lfm3, Qwen2_VL);

   Linear_State : constant := 4;
   Linear_Heads : constant := 2;
   Linear_Taps  : constant := 4;

   --  A quantized row is a whole number of thirty-two element blocks, so a
   --  model whose widths are eight and twelve cannot be quantized at all.
   --  These are the widths the quantized fixture uses instead; everything
   --  else about it is the same.
   Wide_Embedding    : constant := 32;
   Wide_Feed_Forward : constant := 64;
   Wide_Head_Size    : constant := 16;

   --  A k-quant block is 256 elements, so a fixture carrying one has to be
   --  wider again. It is the format a real model most often uses, and it
   --  was unreachable here: every claim about quantized weights, including
   --  what repacking to brain floats costs, was measured on binary32 and
   --  Q8_0 alone.
   --  256 is the smallest embedding a k-quant row can have, so it is what
   --  these are. The feed-forward width was 512 and is 256 for the same
   --  reason the rest of this fixture is small: the independent
   --  implementation it is compared against computes in Long_Float without
   --  a pool, and halving that width took the conformance run from 53
   --  seconds to 36 without giving up a single comparison.
   Deep_Embedding    : constant := 256;
   Deep_Feed_Forward : constant := 256;
   Deep_Head_Size    : constant := 128;

   --  How the fixture stretches the rotation. Plain is a model that says
   --  nothing, which rotates as it was trained.
   type Rope_Stretch is (Plain, Linear, Yarn);

   --  The rank-one difference an adapter fixture carries.
   --
   --  Rank one is enough to say everything a merge has to get right -- the
   --  two matrices are a column and a row, and their product is the outer
   --  product of the two -- and it is small enough that the same numbers
   --  can be written into a model directly, which is what makes the two
   --  files comparable.
   Adapter_Alpha : constant := 2.0;

   --  What an adapter file says it is: a low-rank adapter; a file whose
   --  general.type is not "adapter"; an adapter of another type than
   --  "lora"; and one activated by an invocation sequence.
   type Adapter_Identity is (Low_Rank, Not_An_Adapter, Not_Low_Rank, Activated);

   --  Write an adapter for the tiny model: one rank-one pair, on the query
   --  projection of layer zero.
   --
   --  @param Path Destination path; overwritten if it exists.
   --  @param Half Leave the second matrix of the pair out, so that a file
   --    describing half a difference is refused rather than half applied.
   --  @param Foreign Name the pair after a weight this profile does not
   --    adapt, so that an adapter for another model is refused.
   --  @param Apart Size the pair for the fixture whose key and value head
   --    widths are stated apart, where the weight the adapter touches is not
   --    square. A square weight cannot tell a merge that has its rows and
   --    columns the right way round from one that does not.
   --  @param Rank How many rows the pair has between them. One is enough to
   --    check the arithmetic and is what the merge test uses; a real adapter
   --    is eight to sixty-four, which is what the cost of merging one
   --    depends on.
   --  @param Deep Size the pair for the k-quant fixture's widths rather
   --    than the narrow one's, which is what a model wide enough to be
   --    worth timing a merge on uses.
   --  @param Alpha The alpha the file states, or a negative number for
   --    none: a rank-r adapter is merged at alpha over r, and at the scale
   --    alone where it states none or a nought.
   --  @param Identity What the file says it is: a low-rank adapter, or
   --    something else a merge has to refuse.
   --  @param For_Arch The architecture the file says it adapts.
   procedure Write_Adapter
     (Path     : String;
      Half     : Boolean := False;
      Foreign  : Boolean := False;
      Deep     : Boolean := False;
      Rank     : Positive := 1;
      Apart    : Boolean := False;
      Alpha    : Float := Adapter_Alpha;
      Identity : Adapter_Identity := Low_Rank;
      For_Arch : String := "llama");

   --  The shapes a supported model comes in, and the one place that says
   --  what each of them means.
   --
   --  Both the conformance sweep and the fixture check build every
   --  architecture in every shape, and they used to say separately what a
   --  shape was: the sweep gave a stretched fixture its table of
   --  per-dimension divisors and the check did not, so "stretched" named two
   --  different files for a week. The check then passed a shape the sweep
   --  refused, and four hundred and fifty comparisons went missing while
   --  both halves reported themselves clean. One mapping, used by both, is
   --  the only version of this that cannot drift.
   --
   --  Reaching is the windowed shape and the stretched one at once, and it
   --  is there for a rule neither alone can reach: a Gemma 3 of the 4B and
   --  up stretches its rotation for the layers that see the whole context
   --  and turns its windowed layers as trained, while GPT-OSS stretches
   --  every layer. The engine stretched every Gemma 3 layer for a month
   --  and every crossing agreed, because no fixture windowed and stretched
   --  at once; a published 4B found it. What this shape asks of each
   --  architecture that windows is which of the two it does.
   type Fixture_Shape is (Plain, Windowed, Mixed, Stretched, Apart, Reaching);

   --  Whether an architecture can be built in a shape at all.
   --
   --  Falcon, Phi2 and GPT2 have no gate, so a mixture would hand them a
   --  router in front of experts they cannot route to. GPT2 has no rotation,
   --  so a stretched one gives it a table of per-dimension divisors with no
   --  elements, which the engine refuses as a shape and rightly.
   --
   --  Both pairs were found by something breaking rather than by anyone
   --  asking, and both were then declared twice -- once in the sweep that
   --  skips them and once in the check that confirms they refuse. Twice is
   --  one more than can be kept true by hand, so it is said here, beside the
   --  mapping that says what a shape is, and both read it.
   --
   --  Bert cannot hold three of the five. It has no gate, so a mixture
   --  would route to experts it cannot run; it has no rotation, so a
   --  stretched one hands it a table of divisors with no elements; and a
   --  window is a bound on how far back a position may look, which means
   --  nothing to a model where every position already sees every other.
   --  Nomic_Bert cannot hold the windowed shape for Bert's reason and can
   --  hold the other three: it rotates, so a stretched rotation means
   --  something to it, and its feed-forward is gated, so a router has
   --  experts to route to.
   --
   --  Jina_Bert_V2 cannot hold the windowed one for the same reason as both
   --  of them, nor the stretched one: it rotates nothing at all, and is told
   --  where a token is by a fall-off in the scores instead. Its
   --  feed-forward is gated, so a mixture has experts to route to.
   --
   --  Mamba, Mamba2 and RWKV6 run a state position by position: no
   --  attention to widen or window, no rotation to stretch, no experts to
   --  route to, and the engine refuses a file stating any of them by name.
   --  StableLM has no mixture and Jamba reads values as wide as its keys;
   --  Jamba and DeepSeek2 attend to everything, so neither takes a window.
   --  Neither of those two is declared unable to hold the mixture, which
   --  both are already -- the mixed fixture is their plain one, byte for
   --  byte -- nor DeepSeek2 the widths apart, which its latent attention
   --  always states: a declaration no file can show was only ever kept
   --  true by hand.
   --
   --  @param Kind  Architecture to ask about.
   --  @param Shape Shape to ask about.
   --  @return True when that architecture cannot be built in that shape.
   --
   --  Qwen35 cannot hold the shape with the key and value widths apart:
   --  its full attention carries a gate beside each head, of the head's
   --  width, that scales the head's blend -- so a value width that is not
   --  the head size is a model the architecture does not define, and the
   --  engine refuses it by name.
   function Cannot_Hold
     (Kind : Fixture_Architecture; Shape : Fixture_Shape) return Boolean
   is (case Shape is
         when Mixed => Kind in Falcon | Phi2 | GPT2 | Bert | Starcoder2
                              | Stablelm | Gptneox | Mpt | Mamba | Mamba2
                              | Rwkv6,
         when Stretched =>
           Kind in GPT2 | Bert | Jina_Bert_V2 | Mpt | Mamba | Mamba2 | Rwkv6
                 | Jamba | Deepseek2,
         when Windowed =>
           Kind in Bert | Nomic_Bert | Jina_Bert_V2 | Mamba | Mamba2 | Rwkv6
                 | Jamba | Deepseek2,
         when Apart => Kind in Qwen35 | Mamba | Mamba2 | Rwkv6 | Jamba,
         when Reaching =>
           Kind in GPT2 | Bert | Nomic_Bert | Jina_Bert_V2 | Mpt | Mamba
                 | Mamba2 | Rwkv6 | Jamba | Deepseek2,
         when Plain => False);

   --  Write a fixture in one of those shapes.
   --
   --  @param Result Bytes of the model, allocated here.
   --  @param Format Weight format to encode the matrices in.
   --  @param Kind   Architecture to write.
   --  @param Shape  Which shape, which decides the window, the experts, the
   --    rotation's stretch and its table, and whether the head widths are
   --    stated apart.
   procedure Build_Shaped
     (Result : out Model_Runner.Bytes.Byte_Array_Access;
      Format : Weight_Format := F32;
      Kind   : Fixture_Architecture := Llama;
      Shape  : Fixture_Shape := Plain);

   --  Write the tiny model to a file.
   --
   --  @param Path Destination path; overwritten if it exists.
   --  @param Adds_Beginning Whether the vocabulary declares that it wants a
   --    beginning-of-text marker. False is not a curiosity: real models
   --    declare it, and putting a marker in front of one that does not want
   --    it feeds a sequence no other implementation would.
   --  @param Room Context length the model declares. The default is small
   --    on purpose, so that tests reach the context bound without a large
   --    conversation; a test that needs a turn to complete asks for more.
   --  @param Format Which format the weight matrices take, which also
   --    decides how large the file is: the k-quant formats are written at
   --    the deep widths, so one of those is the fixture to ask for when a
   --    test needs weights spanning more than a page or two. F32 at the
   --    narrow widths is seven kilobytes, which is under two pages, and a
   --    device reading weights where they lie can say almost nothing about
   --    a file that small.
   --  @param Kind Architecture to write. The default is the one the suite's
   --    own fixture is, and naming another is how a caller gets a file of
   --    that shape to run the program against by hand -- which is the only
   --    way to see a whole command work on an architecture the suite
   --    exercises through the library alone.
   --  @param Shape Which shape, which decides the window, the experts and
   --    the stretch, exactly as it does for a fixture built in memory.
   --  @param Byte_Pair Write the alternate byte-pair vocabulary.
   --  @param Template Chat template to carry, or empty for the fixture's
   --    minimal default.
   --  @param Forced_Output Optional ordinary token containing a complete
   --    schema-constrained test response. Empty keeps the normal vocabulary.
   --  @param Forced_Output_Parts Number of sequential ordinary tokens used
   --    for Forced_Output, up to the fixture's thirteen non-control tokens.
   procedure Write
     (Path           : String;
      Adds_Beginning : Boolean := True;
      Room           : Positive := Context;
      Format         : Weight_Format := F32;
      Kind           : Fixture_Architecture := Llama;
      Shape          : Fixture_Shape := Plain;
      Byte_Pair      : Boolean := False;
      Template       : String := "";
      Forced_Output  : String := "";
      Forced_Output_Parts : Positive := 1);

   --  Build the fixture in memory.
   --
   --  @param Result Newly allocated file bytes; the caller frees them.
   --  @param Format Format for the weight matrices. Q8_0 also widens the
   --    model, because the narrow one cannot hold a quantized row.
   --  @param End_Token Identifier the vocabulary declares as its end token.
   --    Varying it is how a test reaches the end-of-sequence path without
   --    depending on which token these weights happen to produce.
   --  @param Adds_Beginning Whether the vocabulary asks for a
   --    beginning-of-text marker.
   --  @param Room Context length the model declares.
   --  @param Kind Which architecture the file declares: its metadata under
   --    that architecture's keys, and whatever that architecture carries --
   --    a bias beside each attention projection for qwen2, a normalization
   --    of every query and key head for qwen3 and qwen3moe. The
   --    architectures also differ in which elements the rotation pairs, and
   --    nothing but a file could tell them apart.
   --  @param Omit_Biases Leave out whatever the declared architecture
   --    carries beside its attention projections -- the biases of a qwen2
   --    file, the head normalizations of a qwen3 one -- so that a model
   --    claiming an architecture it does not carry the weights for is
   --    refused rather than read.
   --  @param Window Sliding-window width the model declares, in positions.
   --    Zero writes no key at all, which is a model that attends to
   --    everything committed. A model with a window is not a model with a
   --    shorter context: the context is what may be held and the window is
   --    what each position may see.
   --  @param Experts How many experts each layer carries. Zero writes a
   --    dense model: one feed-forward block a layer and no router. Any other
   --    count writes a router, a stack of expert matrices, and the metadata
   --    naming both -- including the expert width, which is narrower than the
   --    dense block this fixture would otherwise have.
   --  @param Experts_Used How many of those experts run for one position.
   --    Meaningful only beside a non-zero count.
   --  @param Stretch Which rotary scaling the file declares. Linear states
   --    a factor and nothing else; Yarn states the factor, the context the
   --    model was trained on -- half the one it declares, so the stretch has
   --    something to reach past -- and the two ends of the band it ramps
   --    across.
   --  @param Rope_Table Write a rope_freqs.weight table of per-dimension
   --    divisors. A file states a schedule that is not one number this way,
   --    and a model carrying one that is not applied rotates its long-range
   --    dimensions wrongly while looking healthy on a short prompt.
   --  @param Merged Write the query projection of layer zero with the
   --    adapter fixture's difference already in it. A model built this way
   --    is what a model built plainly and then merged with that adapter has
   --    to become, and comparing the two is what says the merge is the
   --    arithmetic it claims rather than some other arithmetic.
   --  @param Apart_Widths State the key and value head widths in the file,
   --    as different numbers from each other and from the embedding divided
   --    by the head count. Three assumptions at once: that a head is as wide
   --    as the embedding implies, that keys and values are the same width,
   --    and that the attention output is as wide as the embedding.
   --  @param Head_Factor How many times the width the embedding implies
   --    a key head and a value head are: two makes them two hundred and
   --    fifty-six on the deep fixture, which is Gemma's -- the width past
   --    which the device's attention kernel keeps no room -- and which no
   --    fixture had until the device answered every Gemma in nonsense
   --    while every fixture agreed with the processor to the bit.
   --  @param Sections State, for a Qwen35 fixture, that a position has
   --    three parts and how the head's pairs are dealt among them:
   --    qwen35.rope.dimension_sections of [1, 1, 0, 0], one pair by time
   --    and one by the row. A text token has the three equal and reads
   --    the same; a picture's rows do not, and only such a fixture can say
   --    whether the engine turns them by their own row and column.
   --  @param Depth How many blocks to write, or nought for the count the
   --    architecture's fixture has -- two, six for Gemma 3, one past the
   --    stack for the hybrid. Gemma 3's largest size is told from the
   --    others by nothing but its depth, sixty-two, and scales its scores
   --    differently for it: a fixture of that depth is the one file that
   --    can say whether the engine knows so.
   --  @param Code_Norms Write, for a Jina_Bert_V2 fixture, what the code
   --    variant carries and the text one does not: a centred normalization
   --    over the whole of the queries and another over the whole of the
   --    keys, each with its shift, and a third normalization of the
   --    attention sublayer with its shift -- six tensors a block. On by
   --    default, so that the sweeps cross the six with the independent
   --    implementation in every format and shape and the check that moves
   --    every tensor asks whether each of them is read; False writes the
   --    text variant, which carries everything else the same. Nothing for
   --    any other architecture.
   --  @param Byte_Pair Write the vocabulary as a byte-pair one -- a `gpt2`
   --    model with a merge table, pieces in the stand-in alphabet and the
   --    same three control tokens -- instead of a SentencePiece one. That
   --    road had no model of its own: every session, every generated token
   --    and the whole conformance sweep went through SentencePiece, so
   --    nothing said whether a byte-pair vocabulary survives being driven
   --    rather than called.
   --  @param Ranking Build a reranker: a scoring head beside the blocks and
   --    a ranked pooling type, so the model scores a text rather than
   --    embedding it. For the bert kinds; nothing for the rest.
   --  @param Padding Unused tokens past the sixteen, each a row of the
   --    embedding and of the output: what Qwen's larger models do, whose
   --    vocabularies are padded past the tokens their small ones number.
   --    Written on the SentencePiece road only.
   --  @param Expert_Width How wide one expert's feed-forward is, where not
   --    nought: the deep fixture's 256 is a single super-block a row, and a
   --    test of the device's integer walks over a mixture asks for 512 to
   --    walk rows as wide as the real models' narrowest.
   --  @param Long_Rope Whether the file carries LongRoPE's two factor
   --    tables, a trained context of half the room, and a multiplier on the
   --    whole rotation, as Phi-3.5's converter writes them.
   --  @param Sigmoid_Routing Whether a mixture is gated by the logistic,
   --    renormalizes its chosen few, and chooses them by a bias it does not
   --    weight by, as DeepSeek-V3's files state.
   --  @param Expert_Groups How many groups the experts are chosen within,
   --    one of which is used; nought states none.
   --  @param Caps Whether a Gemma2 fixture states its two bounds; one that
   --    does not is an early gemma2 file, bounded by the architecture's.
   --  @param Split_Latent Whether a DeepSeek fixture is written as the
   --    current converter writes one: the key-value up projection split
   --    into attn_k_b and attn_v_b, and the head widths under the _mla
   --    keys beside the latent's under the plain ones. The same values as
   --    the fixture written whole.
   --  @param Alignment The data section's alignment to state, or nought
   --    for the default.
   --  @param Header_Pad Bytes of an extra string in the header, which moves
   --    where the data begins.
   --  @param Pooling_Type The pooling type the file states, on any
   --    architecture, or below nought for the fixture's own choice.
   --  @param Rank_Dense Whether a ranking head has its dense before its
   --    rows, as a BERT cross-encoder's does; not, a head of one projection.
   --  @param Rank_Classes Rows of a ranking head: one score, or Qwen3's two.
   --  @param Rank_Template A reranker's own prompt for a pair, written as
   --    tokenizer.chat_template.rerank, or empty for none.
   --  @param Add_Sep_Token What add_sep_token says, on any road: -1
   --  writes no flag, 0 says no separator, 1 says one.
   --  @param Add_End_Token What add_eos_token says, beside a road that is
   --    not WordPiece's.
   --  @param Unit_Ssm_Norms Whether a Mamba file states its time step, B
   --    and C normalized with no gain, as Falcon-Mamba's does.
   --  @param Rare_Form Whether the file takes its architecture's rarer
   --    published form: Falcon-40B's second attention normalization,
   --    MPT's qk_ln norms, StableLM-2-12B's per-head norms, a Granite
   --    mixture's shared expert, Mistral-Large-3's query temperature on
   --    DeepSeek2, and, for Llama, a key-value head count written as a
   --    per-layer array.
   --  @param Draft_Block Whether the file carries, past its stack, a block
   --    that drafts the next token, as a Qwen3.5's does, on an architecture
   --    released without one.
   --  @param Wide_State Whether a Qwen3.5's linear heads are a hundred and
   --    twenty-eight wide, as the real models' are, rather than four: the
   --    one width the device keeps a state in registers for.
   --  @param Template The chat template the file carries, or empty for the
   --    fixture's own small one.
   --  @param Sampled Whether the file says it is sampled so: temperature
   --    0.6 and top_k 20, as qwen3's do, and top_p 0.8, apart from this
   --    program's own.
   --  @param Forced_Output Optional ordinary token containing a complete
   --    schema-constrained test response. Empty keeps the normal vocabulary.
   --  @param End_After_Output Emit one forced token and then EOS in the plain Llama fixture.
   --  @param Forced_Output_Parts Number of sequential ordinary tokens used
   --    for Forced_Output, up to the fixture's thirteen non-control tokens.
   procedure Build
     (Result         : out Model_Runner.Bytes.Byte_Array_Access;
      Format         : Weight_Format := F32;
      End_Token      : Natural := 2;
      Adds_Beginning : Boolean := True;
      Room           : Positive := Context;
      Kind           : Fixture_Architecture := Llama;
      Omit_Biases    : Boolean := False;
      Byte_Pair      : Boolean := False;
      Window         : Natural := 0;
      Experts        : Natural := 0;
      Experts_Used   : Natural := 0;
      Merged         : Boolean := False;
      Stretch        : Rope_Stretch := Plain;
      Rope_Table     : Boolean := False;
      Apart_Widths   : Boolean := False;
      Head_Factor   : Positive := 1;
      Sections       : Boolean := False;
      Depth          : Natural := 0;
      Code_Norms     : Boolean := True;
      Ranking        : Boolean := False;
      Padding        : Natural := 0;
      Wide_State     : Boolean := False;
      Expert_Width   : Natural := 0;
      Long_Rope      : Boolean := False;
      Sigmoid_Routing : Boolean := False;
      Expert_Groups   : Natural := 0;
      Split_Latent    : Boolean := False;
      Caps            : Boolean := True;
      Alignment       : Natural := 0;
      Header_Pad      : Natural := 0;
      Template        : String := "";
      Draft_Block     : Boolean := False;
      Pooling_Type    : Integer := -1;
      Rank_Dense      : Boolean := True;
      Rank_Classes    : Positive := 1;
      Rank_Template   : String := "";
      Add_End_Token   : Boolean := False;
      Add_Sep_Token   : Integer := -1;
      Unit_Ssm_Norms  : Boolean := False;
      Rare_Form       : Boolean := False;
      Sampled         : Boolean := False;
      Forced_Output   : String := "";
      Forced_Output_Parts : Positive := 1;
      End_After_Output : Boolean := False);

end Tiny_Model;
